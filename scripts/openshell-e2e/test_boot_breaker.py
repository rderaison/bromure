"""The boot breaker in Workspace.start, with nothing booted: `_start` and
`running` are stubbed. Run: python3 -m unittest scripts/openshell-e2e/test_boot_breaker.py
"""

import os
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
        self.limit = e2e.BOOT_FAILURE_LIMIT
        e2e.BOOT_FAILURE_LIMIT = 3

    def tearDown(self):
        e2e._BOOT_FAILED.clear()
        e2e.BOOT_FAILURE_LIMIT = self.limit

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


if __name__ == "__main__":
    unittest.main()
