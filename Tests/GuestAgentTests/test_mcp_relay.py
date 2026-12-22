"""The MCP relay (bromure-mcp-relay.pl) and the Python loop it replaces,
against a fake host on agentd's relay socket.

BROMURE_TEST_SHIM names a generated shim to run instead: with the relay beside
it that covers the hand-over, without it the Python loop (GuestAgentTests.swift
runs both)."""
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest

RELAY_PL = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                        "../../Sources/AgentCoding/Resources/vm-setup/bromure-mcp-relay.pl")
SHIM = os.environ.get("BROMURE_TEST_SHIM")
# The shim, with vsock refused as an OpenShell sandbox does.
REFUSED = """import errno, runpy, socket, sys
real = socket.socket
def refused(family=-1, *a, **k):
    if family == 40:
        raise PermissionError(errno.EPERM, 'Operation not permitted')
    return real(family, *a, **k)
socket.socket = refused
sys.argv = sys.argv[1:]
runpy.run_path(sys.argv[0], run_name='__main__')
"""


class Host:
    """agentd's relay in front of a host MCP server: `serve(conn, line, n)`
    is called for each line, on connection number n."""

    def __init__(self, serve, listen=True):
        self.path = tempfile.mktemp(prefix="bmr", dir="/tmp")
        self.serve, self.hellos, self.lines = serve, [], []
        if listen:
            self.listen()

    def listen(self):
        self.server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.server.bind(self.path)
        self.server.listen(8)
        threading.Thread(target=self._accept, daemon=True).start()

    def _accept(self):
        n = 0
        while True:
            try:
                c, _ = self.server.accept()
            except OSError:
                return
            n += 1
            threading.Thread(target=self._one, args=(c, n), daemon=True).start()

    def _one(self, c, n):
        f = c.makefile("rb")
        port = f.readline().decode().split()[1]
        c.sendall(b"ok\n")
        self.hellos.append((port, f.readline().decode().strip()))
        for line in f:
            self.lines.append((n, line))
            if self.serve(c, line, n) == "drop":
                break
        # Every reference, or the descriptor stays open.
        f.close()
        try:
            c.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        c.close()

    def close(self):
        if getattr(self, "server", None):
            self.server.close()
        if os.path.exists(self.path):
            os.unlink(self.path)


def answer(c, line, n):
    c.sendall((json.dumps({"id": json.loads(line)["id"], "result": {"n": n}, "jsonrpc": "2.0"}) + "\n").encode())


def call(i, method="tools/call", **params):
    return {"jsonrpc": "2.0", "id": i, "method": method, "params": params}


class RelayTests(unittest.TestCase):
    def start(self, host, hello="w3"):
        env = dict(os.environ, BROMURE_VSOCK_RELAY=host.path)
        fds = ()
        if SHIM:
            argv = [sys.executable, "-c", REFUSED, SHIM] + ([hello] if hello else [])
        else:
            r, w = os.pipe()
            os.write(w, hello.encode())
            os.close(w)
            fds = (r,)
            argv = ["/usr/bin/perl", RELAY_PL, "test", "5835", str(r)]
        p = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                             stderr=subprocess.DEVNULL, env=env, pass_fds=fds)
        for fd in fds:
            os.close(fd)

        def end():
            p.kill()
            p.wait()
            p.stdin.close()
            p.stdout.close()
            host.close()
        self.addCleanup(end)
        return p

    def send(self, p, *messages):
        for m in messages:
            p.stdin.write((json.dumps(m) + "\n").encode())
        p.stdin.flush()

    def read(self, p, timeout=10):
        box = []
        t = threading.Thread(target=lambda: box.append(p.stdout.readline()), daemon=True)
        t.start()
        t.join(timeout)
        self.assertTrue(box and box[0], "no answer in time")
        return json.loads(box[0])

    def test_hello_first_then_the_lines_both_ways(self):
        host = Host(answer)
        p = self.start(host)
        self.send(p, call(1), call("a/b"))
        self.assertEqual([self.read(p)["id"], self.read(p)["id"]], [1, "a/b"])
        self.assertEqual([h[1] for h in host.hellos], ["bromure-hello w3"])

    def test_large_messages_survive(self):
        big = "x\\\"é" * 700_000

        def echo(c, line, n):
            m = json.loads(line)
            c.sendall((json.dumps({"result": m["params"], "id": m["id"]}) + "\n").encode())
        p = self.start(Host(echo))
        self.send(p, call(1, text=big))
        self.assertEqual(self.read(p, 30)["result"]["text"], big)
        # Settled: a drop now answers nothing twice (next test's subject).

    def test_a_call_lost_with_the_link_is_answered_and_the_next_one_works(self):
        def serve(c, line, n):
            if n == 1 and json.loads(line)["id"] == 2:
                return "drop"
            answer(c, line, n)
        host = Host(serve)
        p = self.start(host)
        self.send(p, call(1))
        self.assertEqual(self.read(p)["result"], {"n": 1})
        self.send(p, call(2, name="wait"))
        lost = self.read(p)
        self.assertEqual(lost["id"], 2)
        self.assertTrue(lost["result"]["isError"])
        self.assertIn("may or may not", lost["result"]["content"][0]["text"])
        self.send(p, call(3))
        self.assertEqual(self.read(p), {"jsonrpc": "2.0", "id": 3, "result": {"n": 2}})
        self.assertEqual([h[1] for h in host.hellos], ["bromure-hello w3"] * 2)
        # Never run twice: it may have been done.
        self.assertEqual(sum(json.loads(l)["id"] == 2 for _, l in host.lines), 1)

    def test_an_answered_call_isnt_answered_again_when_the_link_drops(self):
        def serve(c, line, n):
            answer(c, line, n)
            return "drop" if n == 1 else None
        p = self.start(Host(serve))
        self.send(p, call(1))
        self.assertEqual(self.read(p)["result"], {"n": 1})
        self.send(p, call(2))
        first = self.read(p)
        self.assertEqual(first["id"], 2)

    def test_half_a_reply_is_dropped_not_glued_to_the_next(self):
        def serve(c, line, n):
            if n == 1:
                c.sendall(b'{"jsonrpc":"2.0","id":1,"resu')
                return "drop"
            answer(c, line, n)
        p = self.start(Host(serve))
        self.send(p, call(1))
        self.assertTrue(self.read(p)["result"]["isError"])
        self.send(p, call(2))
        self.assertEqual(self.read(p)["result"], {"n": 2})

    def test_waits_for_a_host_that_comes_up_later(self):
        host = Host(answer, listen=False)
        p = self.start(host)
        self.send(p, call(1))
        time.sleep(1)
        host.listen()
        self.assertEqual(self.read(p)["result"], {"n": 1})

    def test_ends_with_its_stdin(self):
        p = self.start(Host(answer))
        self.send(p, call(1))
        p.stdin.close()
        self.assertEqual(self.read(p)["id"], 1)
        self.assertEqual(p.wait(10), 0)

    @unittest.skipIf(SHIM, "the Python loop sits in its dial")
    def test_ends_with_its_stdin_while_the_host_is_away(self):
        p = self.start(Host(answer, listen=False))
        time.sleep(0.5)
        p.stdin.close()
        self.assertEqual(p.wait(10), 0)

    @unittest.skipIf(SHIM and not os.path.exists(os.path.join(os.path.dirname(SHIM or ""), "bromure-mcp-relay.pl")),
                     "the Python loop only answers with an error")
    def test_a_lost_handshake_is_asked_again(self):
        def serve(c, line, n):
            if n == 1:
                return "drop"
            answer(c, line, n)
        p = self.start(Host(serve))
        self.send(p, call(1, "initialize"))
        self.assertEqual(self.read(p)["result"], {"n": 2})


if __name__ == "__main__":
    unittest.main()
