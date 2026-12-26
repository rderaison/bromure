"""Cross the guest CLI boundary with two disposable homes."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

helper = Path(__file__).resolve().parents[1] / "Sources/AgentCoding/Resources/vm-setup/teleport.py"


shell = helper.with_name("teleport-export.sh")


class Transfer(unittest.TestCase):
    shell = False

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
        if mode == "export" and self.shell:
            script = shell.read_text() + "\nteleport_export '%s' '%s'" % (self.package, arg)
            return subprocess.check_output(["/bin/bash", "--noprofile", "--norc", "-c", script],
                                           env=dict(os.environ, HOME=str(self.root)), stderr=subprocess.PIPE).decode().strip()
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

    def test_remotes(self):
        for name, url in {"origin": "https://me:secret@github.com/o/r.git", "ssh": "ssh://git:secret@host:22/o/r",
                          "scp": "git@github.com:o/r.git", "query": "https://host/r?token=secret",
                          "local": "/srv/r", "run": "ext::sh -c true", "at": "https://a@b:secret@host/r"}.items():
            self.git("remote", "add", name, url)
        _, digest = self.invoke("export", self.source).split()
        self.assertNotIn(b"secret", self.package.read_bytes())
        dest = self.home / self.invoke("install", digest)
        kept = dict(x.split("\t")[0:2] for x in self.git("remote", "-v", at=dest).decode().splitlines())
        kept = {k: v.split(" ")[0] for k, v in kept.items()}
        at = {"at": "https://host/r"} if "at" in kept else {}
        self.assertEqual(kept, {"origin": "https://github.com/o/r.git", "ssh": "ssh://git@host:22/o/r",
                                "scp": "git@github.com:o/r.git", **at})

    def test_refused(self):
        self.git("checkout", "-q", "--detach")
        with self.assertRaises(subprocess.CalledProcessError):
            self.invoke("export", self.source)
        self.assertFalse(self.package.exists())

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


class FromAMachine(Transfer):
    """Exported on an attached Mac or PC."""
    shell = True

    def test_an_odd_folder(self):
        odd = self.root / 'a "b" \\ c:d'
        self.source.rename(odd)
        self.source = odd
        (odd / "test").write_text("changed")
        (odd / "old").write_text("x")
        self.git("add", "old")
        _, digest = self.invoke("export", odd).split()
        dest = self.home / self.invoke("install", digest)
        self.assertEqual(self.git("status", "--porcelain"), self.git("status", "--porcelain", at=dest))

    def test_nothing_else_unpacked(self):
        import hashlib, io, tarfile
        for name, kind in (("../evil", tarfile.REGTYPE), ("staged", tarfile.SYMTYPE)):
            with tarfile.open(self.package, "w") as t:
                i = tarfile.TarInfo(name)
                i.type, i.linkname = kind, "/etc/passwd" if kind == tarfile.SYMTYPE else ""
                t.addfile(i, io.BytesIO())
            with self.assertRaises(subprocess.CalledProcessError):
                self.invoke("install", hashlib.sha256(self.package.read_bytes()).hexdigest())
        self.assertEqual(list(self.home.glob("teleport-*")), [])


if __name__ == "__main__":
    unittest.main()
