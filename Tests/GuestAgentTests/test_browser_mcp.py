import json
import socket
import threading
import time
import unittest

from guest import load


class FakeCDP:
    """A browser whose page answers `reply(method, params)`: a result, an
    exception to die with, or None for no answer."""

    def __init__(self, m, reply):
        self.m, self.reply, self.seen, self.connects = m, reply, [], 0

        class Client(m.CDPClient):
            def _connect(c):
                self.connects += 1
                ours, theirs = socket.socketpair()
                c.ws, c.session, c.target_id = ours, "s", "t"
                threading.Thread(target=self.serve, args=(theirs,), daemon=True).start()

            # Newline-framed: the WebSocket framing isn't what's tested.
            def _send_frame(c, text):
                c.ws.sendall(text.encode() + b"\n")

            def _recv_frame(c):
                line = b""
                while not line.endswith(b"\n"):
                    b = c.ws.recv(1)
                    if not b:
                        raise RuntimeError("ws eof")
                    line += b
                return line
        self.client = lambda: Client("ip", 1, "secret")

    def serve(self, s):
        for line in s.makefile("rb"):
            msg = json.loads(line)
            if msg["method"] == "Target.getTargetInfo":
                r = {}
            else:
                self.seen.append(msg["method"])
                r = self.reply(msg["method"], msg.get("params"))
            if isinstance(r, Exception):
                s.shutdown(socket.SHUT_RDWR)
                return
            if r is not None:
                s.sendall(json.dumps({"id": msg["id"], "result": r}).encode() + b"\n")


class CDPTools(unittest.TestCase):
    def setUp(self):
        self.m = load("bromure-browser-mcp")
        self.m.log = lambda *a: None

    def tool(self, reply, name, **args):
        self.cdp = FakeCDP(self.m, reply)
        srv = self.m.Server()
        srv._fetch_endpoint = self.cdp.client
        self.srv = srv
        return self.again(name, **args)

    def again(self, name, **args):
        return self.srv._cdp_tool({"id": 1, "method": "tools/call",
                                   "params": {"name": name, "arguments": args}})["result"]

    def test_a_script_that_throws_runs_once(self):
        r = self.tool(lambda *a: {"exceptionDetails": {"text": "boom"}}, "browser_evaluate", expression="x()")
        self.assertTrue(r["isError"])
        self.assertIn("boom", r["content"][0]["text"])
        self.assertEqual(self.cdp.seen, ["Runtime.evaluate"])

    def test_a_script_whose_link_drops_runs_once_a_read_is_repeated(self):
        r = self.tool(lambda *a: RuntimeError(), "browser_evaluate", expression="x()")
        self.assertTrue(r["isError"])
        self.assertEqual(len(self.cdp.seen), 1)
        answers = iter([RuntimeError(), {"result": {"value": "text"}}])
        r = self.tool(lambda *a: next(answers), "browser_get_text")
        self.assertEqual(r["content"][0]["text"], "text")
        self.assertEqual(len(self.cdp.seen), 2)

    def test_tools_follow_the_tab_on_screen(self):
        self.tool(lambda *a: {"result": {"value": "x"}}, "browser_get_text")
        self.assertEqual(self.cdp.connects, 1)
        tabs = [{"id": "t", "active": True}, {"id": "u", "active": False}]
        text = json.dumps(tabs)
        self.srv.host.sock = object()
        self.srv.host.request = lambda obj, timeout=0: {"result": {"content": [{"text": text}]}}
        self.again("browser_get_text")
        self.assertEqual(self.cdp.connects, 1)
        text = json.dumps([{"id": "t", "active": False}, {"id": "u", "active": True}])
        self.again("browser_get_text")
        self.assertEqual((self.cdp.connects, self.srv.cdp.wanted), (2, "u"))
        # A host that can't say leaves it where it is.
        self.srv.cdp.target_id = "u"
        self.srv.host.request = lambda obj, timeout=0: {"error": {"message": "no"}}
        self.again("browser_get_text")
        self.assertEqual(self.cdp.connects, 2)

    def test_it_attaches_to_the_tab_on_screen_else_the_first(self):
        for wanted, got in (("b", "b"), ("gone", "a"), (None, "a")):
            c = self.m.CDPClient("ip", 1, "secret")
            c._browser_ws_path = lambda: "/"
            c._ws_upgrade = lambda path: None
            infos = [{"type": "page", "targetId": "d", "url": "devtools://x"}, {"type": "worker", "targetId": "b2"},
                     {"type": "page", "targetId": "a"}, {"type": "page", "targetId": "b"}]
            c._raw_call = lambda method, *a, **k: {"targetInfos": infos, "sessionId": "s"}
            c.wanted = wanted
            c._connect()
            self.assertEqual(c.target_id, got)

    def test_the_call_not_the_socket_sets_the_wait(self):
        self.m.CDP_CONNECT_TIMEOUT = 0.1

        def slow(*a):
            time.sleep(0.4)
            return {"result": {"value": 7}}
        self.assertEqual(self.tool(slow, "browser_evaluate", expression="p")["content"][0]["text"], "7")
        with self.assertRaisesRegex(Exception, "timed out"):
            self.cdp.client().evaluate("p", timeout=0.2)
        # wait_for adds its own time.
        self.m.CDP_CALL_TIMEOUT = 0.2
        self.assertNotIn("isError", self.tool(slow, "browser_wait_for", selector="a", timeout=1000))

    def test_a_link_that_died_between_tools_is_made_again(self):
        self.tool(lambda *a: {"result": {"value": 1}}, "browser_evaluate", expression="1")
        self.srv.cdp.ws.shutdown(socket.SHUT_RDWR)
        r = self.again("browser_evaluate", expression="2")
        self.assertNotIn("isError", r)
        self.assertEqual((self.cdp.connects, len(self.cdp.seen)), (2, 2))


class HostChannel(unittest.TestCase):
    def setUp(self):
        self.m = load("bromure-browser-mcp")
        self.m.log = lambda *a: None
        self.seen = []

    def channel(self, serve):
        def connect(port):
            ours, theirs = socket.socketpair()

            def run():
                for line in theirs.makefile("rb"):
                    self.seen.append(json.loads(line))
                    if serve(theirs, self.seen[-1], len(self.seen)) == "drop":
                        theirs.shutdown(socket.SHUT_RDWR)
                        return
            threading.Thread(target=run, daemon=True).start()
            return ours
        self.m.vsock_connect = connect
        return self.m.HostChannel()

    def test_a_silent_host_is_given_up_on(self):
        ch = self.channel(lambda *a: None)
        t = time.time()
        r = ch.request({"id": 1, "method": "tools/call"}, timeout=0.3)
        self.assertLess(time.time() - t, 3)
        self.assertIn("didn't answer", r["error"]["message"])
        self.assertEqual(len(self.seen), 1)

    def test_a_tool_call_is_never_sent_twice_the_handshake_is(self):
        def drops_first(s, msg, n):
            if n == 1:
                return "drop"
            s.sendall(json.dumps({"id": msg["id"], "result": {}}).encode() + b"\n")
        r = self.channel(drops_first).request({"id": 1, "method": "tools/call", "params": {"name": "browser_new_tab"}})
        self.assertIn("may or may not", r["error"]["message"])
        self.assertEqual(len(self.seen), 1)
        self.seen.clear()
        self.assertEqual(self.channel(drops_first).request({"id": 2, "method": "initialize"})["result"], {})
        self.assertEqual(len(self.seen), 2)


if __name__ == "__main__":
    unittest.main()
