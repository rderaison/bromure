"""The boot breaker in Workspace.start, with nothing booted: `_start` and
`running` are stubbed. Run: python3 -m unittest scripts/openshell-e2e/test_boot_breaker.py
"""

import os
import subprocess
import sys
import unittest

os.environ.setdefault("E2E_HOST_IP", "127.0.0.1")
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import bromure_e2e as e2e  # noqa: E402


class FakeWorkspace(e2e.Workspace):
    def __init__(self, name, boots=True, up=False, log=None):
        super().__init__(name)
        self.boots, self.up, self.log = boots, up, log if log is not None else []

    def running(self):
        return self.up

    def _start(self):
        self.log.append(self.name)
        if not self.boots:
            raise RuntimeError(f"{self.name} never became ready")


class BootBreakerTests(unittest.TestCase):
    def setUp(self):
        e2e._BOOT_FAILED.clear()
        e2e._CLI_HUNG = ""
        self.limit, self.cli = e2e.BOOT_FAILURE_LIMIT, e2e.cli
        e2e.BOOT_FAILURE_LIMIT = 3

    def tearDown(self):
        e2e._BOOT_FAILED.clear()
        e2e._CLI_HUNG = ""
        e2e.BOOT_FAILURE_LIMIT, e2e.cli = self.limit, self.cli

    def test_hung_vm_ls_with_the_breaker_open_is_asked_once(self):
        """Finding: "Open boot breaker repeats 120-second vm ls timeouts for
        every later scenario". Past the limit, each case asked `vm ls` before
        the failure was kept: a CLI that hangs was waited out every time."""
        calls = []

        def cli(*args, timeout=120):
            calls.append((args, timeout))
            raise subprocess.TimeoutExpired(["bromure-ac", *args], timeout)
        e2e.cli = cli
        for name in ("A", "B", "C"):
            with self.assertRaises(RuntimeError):
                FakeWorkspace(name, boots=False).start()

        class Real(e2e.Workspace):   # its own running(): the CLI's `vm ls`
            def _start(self):
                raise AssertionError("nothing is booted past the limit")
        for name in ("D", "D", "D", "E"):
            with self.assertRaises(RuntimeError) as cm:
                Real(name).start()
            self.assertIn("A", str(cm.exception))
        self.assertEqual(len(calls), 1, calls)
        self.assertEqual(calls[0], (("vm", "ls"), e2e.LS_TIMEOUT))
        self.assertIn("D", e2e._BOOT_FAILED)
        # Nor a restart's or a teardown's `vm ls` / `vm kill`.
        for start in (lambda w: w.start(stop_first=True), lambda w: w.start(stop_if_running=True)):
            with self.assertRaises(RuntimeError):
                start(Real("F"))
        Real("G").stop()
        self.assertEqual(len(calls), 1)

    def test_a_hang_before_the_limit_is_kept_whichever_call_hung(self):
        """The credential workspaces' `vm ls` before a restart, and a
        restart's `vm kill`, ran outside start's handler: a hang there was
        neither kept nor counted."""
        calls = []

        def cli(*args, timeout=120):
            calls.append(args)
            raise subprocess.TimeoutExpired(["bromure-ac", *args], timeout)
        e2e.cli = cli
        with self.assertRaises(RuntimeError):
            e2e.Workspace("Creds").start(stop_if_running=True)   # its vm ls
        with self.assertRaises(RuntimeError):
            e2e.Workspace("Restart").start(stop_first=True)      # its vm kill
        self.assertEqual(list(e2e._BOOT_FAILED), ["Creds", "Restart"])
        self.assertTrue(e2e._CLI_HUNG)
        self.assertEqual(calls, [("vm", "ls"), ("vm", "kill", "Restart")])
        with self.assertRaises(RuntimeError):                    # kept: not asked again
            e2e.Workspace("Creds").start(stop_if_running=True)
        self.assertEqual(len(calls), 2)

    def test_one_profile_failing_three_times_doesnt_stop_others(self):
        """The finding: three scenarios on one profile that can't boot."""
        log = []
        bad = FakeWorkspace("E2E OpenShell", boots=False, log=log)
        for _ in range(3):
            with self.assertRaises(RuntimeError):
                bad.start()
        self.assertEqual(log, ["E2E OpenShell"], "a failed workspace isn't booted again")
        FakeWorkspace("E2E OpenShell Creds 1", log=log).start()
        self.assertEqual(log[-1], "E2E OpenShell Creds 1")
        # Its success cleared the record: the failed one is tried again.
        with self.assertRaises(RuntimeError):
            bad.start()
        self.assertEqual(log.count("E2E OpenShell"), 2)

    def test_distinct_failures_reach_the_limit(self):
        log = []
        for i in range(3):
            with self.assertRaises(RuntimeError):
                FakeWorkspace(f"W{i}", boots=False, log=log).start()
        with self.assertRaises(RuntimeError) as cm:
            FakeWorkspace("W3", log=log).start()
        self.assertIn("first: W0", str(cm.exception))
        self.assertNotIn("W3", log, "past the limit nothing else boots")
        # One already up is still tried, and its success clears the record.
        FakeWorkspace("Up", up=True, log=log).start()
        FakeWorkspace("W4", log=log).start()
        self.assertEqual(log[-2:], ["Up", "W4"])

    def test_no_restart_past_the_limit(self):
        """Finding: "Credential and advisor restarts can boot a VM after the
        boot failure limit". A running workspace passed the breaker's check,
        then `stop_if_running` killed it and `_start` booted it again."""
        log = []
        for i in range(3):
            with self.assertRaises(RuntimeError):
                FakeWorkspace(f"W{i}", boots=False, log=log).start()
        kills = []

        class Up(FakeWorkspace):
            def stop(self):
                kills.append(self.name)
                self.up = False
        for start in (lambda w: w.start(stop_if_running=True), lambda w: w.start(stop_first=True)):
            w = Up("Creds", up=True, log=log)
            with self.assertRaises(RuntimeError) as cm:
                start(w)
            self.assertIn("first: W0", str(cm.exception))
            self.assertTrue(w.up)
            e2e._BOOT_FAILED.pop("Creds")
        self.assertEqual(kills, [], "nothing is stopped")
        self.assertNotIn("Creds", log, "nothing is booted")

    def test_limit_must_be_at_least_one(self):
        """Finding: "Zero boot failure limit raises StopIteration for stopped
        workspaces". A limit of 0 was past before any failure, and read the
        first of none."""
        for raw in ("0", "-2", "three", ""):
            with self.assertRaises(ValueError) as cm:
                e2e._boot_failure_limit(raw)
            self.assertIn("E2E_BOOT_FAILURE_LIMIT", str(cm.exception))
        self.assertEqual(e2e._boot_failure_limit("1"), 1)
        self.assertEqual(e2e._boot_failure_limit("3"), 3)
        # At the smallest limit, a stopped workspace's refusal names a reason.
        e2e.BOOT_FAILURE_LIMIT = 1
        with self.assertRaises(RuntimeError):
            FakeWorkspace("A", boots=False).start()
        with self.assertRaises(RuntimeError) as cm:
            FakeWorkspace("B").start()
        self.assertIn("first: A", str(cm.exception))

class PurgeLeftoversTests(unittest.TestCase):
    def setUp(self):
        self.control, self.cli, self.sleep = e2e.control, e2e.cli, e2e.time.sleep
        self.own = set(e2e.OWN_WORKSPACES)
        e2e.time.sleep = lambda _: None
        e2e.OWN_WORKSPACES.clear()
        for n in ("E2E OpenShell", "E2E OpenShell Creds 1", "E2E validation root", "E2E OpenShell Empty",
                  "E2E OpenShell Garbled"):
            e2e.own(n)

    def tearDown(self):
        e2e.control, e2e.cli, e2e.time.sleep = self.control, self.cli, self.sleep
        e2e.OWN_WORKSPACES.clear()
        e2e.OWN_WORKSPACES.update(self.own)

    def run_purge(self, listed, answers, running=()):
        running, deleted, killed = set(running), [], []

        def control(method, path, body=None, timeout=30):
            if method == "GET":
                return {"profiles": [{"name": n} for n in listed]}
            name = e2e.urllib.parse.unquote(path[len("/profiles/"):])
            if name in running:
                return {"ok": False, "error": "running"}
            deleted.append(name)
            return answers.get(name, {"ok": True})

        def cli(*args, timeout=120):
            killed.append(args)
            running.discard(args[2])
        e2e.control, e2e.cli = control, cli
        return e2e.purge_leftovers(), deleted, killed

    def test_only_the_replays_own_names_a_running_one_stopped_first(self):
        """Finding: workspaces kept from an earlier build were held by the
        base-image upgrade question; every case on them failed."""
        gone, deleted, killed = self.run_purge(
            ["E2E OpenShell", "E2E OpenShell Creds 1", "E2E validation root", "My project", "ACE2E_OpenShell"],
            {}, running={"E2E OpenShell Creds 1"})
        self.assertEqual(gone, ["E2E OpenShell", "E2E OpenShell Creds 1", "E2E validation root"])
        self.assertEqual(deleted, gone)
        self.assertEqual(killed, [("vm", "kill", "E2E OpenShell Creds 1")])

    def test_a_name_sharing_the_prefix_is_kept(self):
        """Finding: "Cleanup selects unrelated workspaces sharing the
        replay's name prefix" -- CI runs in the account's own home."""
        gone, deleted, _ = self.run_purge(
            ["E2E OpenShell demo", "E2E OpenShell Creds 2", "E2E validation of mine", "E2E OpenShell"], {})
        self.assertEqual(deleted, ["E2E OpenShell"])
        self.assertEqual(gone, ["E2E OpenShell"])

    def test_an_empty_or_garbled_answer_is_no_deletion(self):
        """Finding: "Empty and malformed deletion responses incorrectly count
        as successful deletions"."""
        gone, deleted, killed = self.run_purge(
            ["E2E OpenShell Empty", "E2E OpenShell Garbled", "E2E OpenShell"],
            {"E2E OpenShell Empty": {}, "E2E OpenShell Garbled": {"raw": "<html>"}})
        self.assertEqual(gone, ["E2E OpenShell"])
        self.assertEqual(killed, [], "only an explicit refusal stops a workspace")

    def test_the_scenarios_register_every_name_they_use(self):
        import scenarios_rust_a, scenarios_rust_b, scenarios_python  # noqa: F401
        e2e.OWN_WORKSPACES.update(self.own)
        for n in ("E2E OpenShell", "E2E OpenShell Creds WebSocket", "E2E OpenShell Creds Egress",
                  "E2E OpenShell Creds Binding", "E2E OpenShell Advisor", "E2E validation ambiguity",
                  "E2E validation root user", "E2E validation traversal", "E2E validation broad"):
            self.assertIn(n, e2e.OWN_WORKSPACES)


if __name__ == "__main__":
    unittest.main()
