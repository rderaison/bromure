"""Run the actual VM helper with disposable repositories and hook events."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

helper = Path(__file__).resolve().parents[1] / "Sources/AgentCoding/Resources/vm-setup/turn-checkpoints.py"


class Checkpoints(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.repo = self.home / "project folder"
        self.repo.mkdir()
        self.file = self.repo / "unit"
        self.env = dict(os.environ, HOME=str(self.home))
        self.git("init", "-qb", "main")

    def git(self, *args):
        return subprocess.check_output(["git", *args], cwd=self.repo, env=self.env)

    def invoke(self, mode, *args, event=""):
        result = subprocess.run([sys.executable, helper, mode, *args], cwd=self.repo, env=self.env,
                                input=json.dumps({"hook_event_name": event, "prompt": "private"}).encode(),
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        if result.returncode:
            raise ValueError(result.stderr.decode())
        if result.stdout:
            return json.loads(result.stdout)

    def latest(self):
        row = self.invoke("list")["entries"][0]
        return row["id"], row["oid"]

    def test_hooks_and_restore(self):
        (self.repo / ".gitignore").write_text(".env\n")
        ignored = self.repo / ".env"
        ignored.write_text("local")
        self.file.write_text("staged")
        self.git("add", ".")
        self.file.write_text("before")
        self.invoke("hook", event="UserPromptSubmit")
        old = self.latest()
        self.file.write_text("after")
        extra = self.repo / "extra"
        extra.write_bytes(bytes(range(256)))
        self.invoke("hook", event="PreToolUse")
        self.invoke("hook", event="Stop")
        self.assertEqual([e["label"] for e in self.invoke("list")["entries"]], ["After turn", "Before turn"])
        self.assertNotIn(b"private", self.git("cat-file", "-p", old[1]))
        self.assertNotIn(b".env", self.git("ls-tree", old[1]))
        preview = self.invoke("diff", *old)
        self.assertIn("+before", preview["preview"])
        self.invoke("restore", *old, preview["tree"])
        self.assertEqual(self.file.read_text(), "before")
        self.assertFalse(extra.exists())
        self.assertEqual(self.git("show", ":unit"), b"staged")
        self.assertEqual(ignored.read_text(), "local")
        self.assertEqual(self.git("branch", "--show-current"), b"main\n")
        backup = self.latest()
        self.invoke("restore", *backup, self.invoke("diff", *backup)["tree"])
        self.assertEqual(extra.read_bytes(), bytes(range(256)))

    def test_changed_since_preview(self):
        self.invoke("save")
        old = self.latest()
        self.file.write_text("start")
        tree = self.invoke("diff", *old)["tree"]
        self.file.write_text("manual work")
        with self.assertRaisesRegex(ValueError, "changed since"):
            self.invoke("restore", *old, tree)
        self.assertEqual(self.file.read_text(), "manual work")

    def test_branch_scope(self):
        self.file.write_text("work")
        self.invoke("save")
        old = self.latest()
        self.file.write_text("new")
        folder = self.invoke("branch", *old)["folder"]
        self.assertEqual((self.home / folder / "unit").read_text(), "work")
        self.assertEqual(self.file.read_text(), "new")
        self.git("symbolic-ref", "HEAD", "refs/heads/other")
        self.assertEqual(self.invoke("list")["entries"], [])
        with self.assertRaisesRegex(ValueError, "expired"):
            self.invoke("diff", *old)

    def test_ignored_collision(self):
        self.file.write_text("saved")
        self.invoke("save")
        old = self.latest()
        (self.repo / ".gitignore").write_text("unit\n")
        self.file.write_text("ignored manual file")
        with self.assertRaises(ValueError):
            self.invoke("restore", *old, self.invoke("diff", *old)["tree"])
        self.assertEqual(self.file.read_text(), "ignored manual file")

    def test_disabled(self):
        self.assertFalse(self.invoke("toggle")["enabled"])
        self.invoke("hook", event="Stop")
        self.assertEqual(self.invoke("list")["entries"], [])
        self.assertTrue(self.invoke("toggle")["enabled"])

    def test_retention(self):
        for n in range(52):
            self.file.write_text(str(n))
            self.invoke("save")
        rows = self.invoke("list")["entries"]
        self.assertEqual(len(rows), 50)
        self.assertEqual(self.git("show", rows[-1]["oid"] + ":unit"), b"2")


if __name__ == "__main__":
    unittest.main()
