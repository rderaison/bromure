"""Run inside each VM. Transfer one Git branch and its two layers of edits."""
import hashlib
import json
import os
import re
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import urllib.parse
import zipfile

LIMIT = 128 * 1024 * 1024


def git(*args, index=None):
    env = dict(os.environ, GIT_OPTIONAL_LOCKS="0", GIT_TERMINAL_PROMPT="0")
    if index:
        env["GIT_INDEX_FILE"] = str(index)
        env["GIT_OBJECT_DIRECTORY"] = str(index.parent / "objects")
        env["GIT_ALTERNATE_OBJECT_DIRECTORIES"] = json.dumps(
            git("rev-parse", "--path-format=absolute", "--git-path", "objects").decode().rstrip("\n"),
            ensure_ascii=False)
    return subprocess.check_output(["git", "-c", "core.hooksPath=/dev/null", *args], env=env)


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(path):
    with path.open("rb") as f:
        h = hashlib.sha256()
        for data in iter(lambda: f.read(1048576), b""):
            h.update(data)
        return h.hexdigest()


def current_head():
    result = subprocess.run(["git", "rev-parse", "--verify", "-q", "HEAD"], stdout=subprocess.PIPE)
    if result.returncode == 1:
        return b""  # New AC session with an unborn branch.
    result.check_returncode()
    return result.stdout.strip()


def plain_url(url):
    """A remote's address without any secret in it; "" for one left behind:
    a local path, or a transport that runs a command."""
    if re.fullmatch(r"(\w[\w.-]*@)?\w[\w.-]+:(?!//|-)[\w./~+-]+", url):
        return url  # git@host:owner/project
    try:
        u = urllib.parse.urlsplit(url)
        if u.scheme not in ("https", "http", "ssh") or not u.hostname or u.query or u.fragment:
            return ""
        host = u.netloc.rpartition("@")[2]
        if host.startswith("-") or (u.username or "").startswith("-"):
            return ""
        if u.scheme == "ssh" and u.username:
            host = u.username + "@" + host
        return urllib.parse.urlunsplit((u.scheme, host, u.path, "", ""))
    except ValueError:
        return ""


def remotes():
    found = {}
    for name in git("remote").decode().split("\n"):
        if re.fullmatch(r"\w[\w./-]*", name):
            r = subprocess.run(["git", "config", "--local", "--get", "remote." + name + ".url"], stdout=subprocess.PIPE)
            url = plain_url(r.stdout.decode(errors="replace").rstrip("\n"))
            if url:
                found[name] = url
    return found


def export(folder, package):
    os.chdir(folder)
    require(not git("rev-parse", "--show-prefix").strip(), "Select a session at a Git repository root.")
    ref = git("symbolic-ref", "HEAD").strip().decode()
    head = current_head()
    require(not git("ls-files", "-u"), "Resolve conflicts first.")
    require(not any(x.startswith(b"160000 ") for x in git("ls-files", "-s", "-z").split(b"\0")),
            "Submodules are not supported.")
    staged_files = git("ls-files", "--stage", "-z")
    with tempfile.TemporaryDirectory() as tmp:
        scratch = Path(tmp) / "index"
        bundle = Path(tmp) / "branch.bundle"
        # Never put uncommitted content in the source object database.
        # Read its objects as alternates and write into disposable storage.
        (Path(tmp) / "objects").mkdir()
        original = Path(git("rev-parse", "--git-path", "index").decode().rstrip("\n"))
        if original.exists():
            shutil.copyfile(original, scratch)
        else:
            git("read-tree", "--empty", index=scratch)
        index = git("write-tree", index=scratch).strip().decode()
        scratch.unlink()  # discard cached file timestamps before reading edits
        git("read-tree", index, index=scratch)
        git("add", "-A", "--", ".", index=scratch)
        diff = ("diff", "--no-ext-diff", "--no-textconv", "--binary", "--no-renames")
        if head:
            staged = git(*diff, head, index, index=scratch)
        else:
            staged = git(*diff, "--cached")
        edits = git(*diff, "--cached", index, index=scratch)
        if head:
            git("bundle", "create", str(bundle), ref)
        else:
            bundle.touch()
        require(bundle.stat().st_size + len(staged) + len(edits) < LIMIT, "Transfer exceeds 128 MiB.")
        require(current_head() == head and git("symbolic-ref", "HEAD").strip().decode() == ref
                and git("ls-files", "--stage", "-z") == staged_files, "Branch or index changed. Retry when idle.")
        with zipfile.ZipFile(package, "x") as z:
            z.write(bundle, "branch.bundle")
            z.writestr("staged", staged)
            z.writestr("edits", edits)
            z.writestr("ref", ref)
            z.writestr("head", head)
            z.writestr("remotes", json.dumps(remotes()))
    return package.stat().st_size, digest(package)


def install(package, expected):
    require(digest(package) == expected, "Incomplete transfer.")
    root = Path(tempfile.mkdtemp(prefix="teleport-", dir=Path.home()))
    try:
        # A checkout like any other: a web server or a container reads it.
        root.chmod(0o755)
        os.umask(0o022)
        os.chdir(root)
        with zipfile.ZipFile(package) as z, tempfile.TemporaryDirectory() as tmp:
            require(sum(i.file_size for i in z.infolist()) <= LIMIT, "Oversize package.")
            bundle = Path(tmp) / "branch.bundle"
            bundle.write_bytes(z.read("branch.bundle"))
            ref = z.read("ref").decode()
            require(ref.startswith("refs/heads/"), "Missing branch.")
            git("check-ref-format", ref)
            git("init", "-q")
            git("symbolic-ref", "HEAD", ref)
            if z.read("head"):
                git("fetch", "--quiet", "--no-tags", str(bundle), ref)
                require(git("rev-parse", "FETCH_HEAD").strip() == z.read("head"), "Branch changed.")
                git("reset", "--hard", "FETCH_HEAD")
            for name in ("staged", "edits"):
                patch = Path(tmp) / name
                patch.write_bytes(z.read(name))
                if patch.stat().st_size:
                    flags = ["--index"] if name == "staged" else []
                    git("apply", "--whitespace=nowarn", *flags, str(patch))
            for name, url in json.loads(z.read("remotes")).items():
                require(re.fullmatch(r"\w[\w./-]*", name) and url == plain_url(url), "Bad remote.")
                git("remote", "add", name, url)
        return root.name
    except BaseException:
        os.chdir(root.parent)
        shutil.rmtree(root)
        raise


if __name__ == "__main__":
    os.umask(0o077)
    mode, path, arg = sys.argv[1:]
    if mode == "export":
        print(*export(arg, Path(path)))
    elif mode == "install":
        print(install(Path(path), arg))
