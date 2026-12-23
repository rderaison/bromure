"""Cross the guest CLI boundary with two disposable homes."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

helper = Path(__file__).resolve().parents[1] / "Sources/AgentCoding/Resources/vm-setup/teleport.py"


class Transfer(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.home = self.root / "destination"
        self.home.mkdir()
        self.source = self.root / "my repo"
        self.source.mkdir()
        self.package = self.root / "transfer"
        self.git("init", "-qb", "work/thing")
        self.git("config", "user.email", "test@example.org")
        self.git("config", "user.name", "Unit")
        (self.source / "test").write_text("first")
        (self.source / ".gitignore").write_text(".env\n")
        self.git("add", ".")
        self.git("commit", "-qm", "initial")

    def git(self, *args, at=None):
        return subprocess.check_output(["git", *args], cwd=at or self.source,
                                       env=dict(os.environ, HOME=str(self.root)))

    def invoke(self, mode, arg):
        return subprocess.check_output([sys.executable, "-c", helper.read_text(), mode, self.package, arg],
                                       env=dict(os.environ, HOME=str(self.home)), stderr=subprocess.PIPE).decode().strip()

    def test_a_remote_keeps_no_secret_and_runs_nothing(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("teleport_helper", helper)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        for url, kept in {
            "https://github.com/o/r": "https://github.com/o/r",
            "https://u:secret@host:8443/o/r": "https://host:8443/o/r",
            "ssh://git:secret@host:22/o/r": "ssh://git@host:22/o/r",
            "git@github.com:o/r.git": "git@github.com:o/r.git",
            "git@host.example:/srv/r": "git@host.example:/srv/r",
            "https://host/r?token=secret": "", "https://host/r#secret": "",
            "git@-host:o/r": "", "-user@host:o/r": "", "-host:o/r": "", "git@host:-r": "",
            "ssh://-host/r": "", "ssh://git@-host/r": "", "ssh://-user@host/r": "",
            "ext::sh -c true": "", "ext::sh": "", "file:///srv/r": "", "/srv/r": "", "C:/r": "", "": "",
        }.items():
            self.assertEqual(module.plain_url(url), kept, url)

    def test_layers(self):
        (self.source / "test").write_text("staged")
        self.git("add", ".")
        (self.source / "test").write_text("modified")
        (self.source / "new file").write_bytes(os.urandom(300000))
        (self.source / ".env").write_text("local")
        self.git("remote", "add", "origin", "local")
        before = self.git("status", "--porcelain")
        objects = self.git("count-objects", "-v")
        index = self.source / ".git/index"
        original = index.read_bytes()
        size, digest = self.invoke("export", self.source).split()
        self.assertEqual(int(size), self.package.stat().st_size)
        self.assertEqual(self.git("count-objects", "-v"), objects)
        self.assertEqual(index.read_bytes(), original)
        dest = self.home / self.invoke("install", digest)
        self.assertFalse((dest / ".env").exists())
        self.assertEqual(self.git("remote", at=dest), b"")
        self.assertEqual(before, self.git("status", "--porcelain"))
        for args in [("status", "--porcelain"), ("rev-parse", "HEAD"), ("branch", "--show-current"),
                     ("diff", "--cached"), ("diff",)]:
            self.assertEqual(self.git(*args), self.git(*args, at=dest))
        self.assertEqual((dest / "new file").read_bytes(), (self.source / "new file").read_bytes())

    def test_new_session(self):
        self.git("symbolic-ref", "HEAD", "refs/heads/empty")
        (self.source / "test").write_bytes(b"not staged")
        _, digest = self.invoke("export", self.source).split()
        dest = self.home / self.invoke("install", digest)
        self.assertEqual(self.git("status", "--porcelain"), self.git("status", "--porcelain", at=dest))
        self.assertEqual(self.git("diff", "--cached"), self.git("diff", "--cached", at=dest))

    def test_corrupt(self):
        _, digest = self.invoke("export", self.source).split()
        self.package.write_bytes(b"short")
        with self.assertRaises(subprocess.CalledProcessError):
            self.invoke("install", digest)
        self.assertEqual(list(self.home.glob("teleport-*")), [])

    def test_no_partial_subfolder(self):
        sub = self.source / "sub"
        sub.mkdir()
        with self.assertRaises(subprocess.CalledProcessError):
            self.invoke("export", sub)


if __name__ == "__main__":
    unittest.main()
