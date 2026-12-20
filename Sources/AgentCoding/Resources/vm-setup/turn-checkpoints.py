"""Local worktree history. No prompt text, real-index writes or branch resets."""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time


def git(*args, index=None, data=None, optional=False):
    env = dict(os.environ, GIT_OPTIONAL_LOCKS="0", GIT_TERMINAL_PROMPT="0",
               GIT_AUTHOR_NAME="Bromure", GIT_AUTHOR_EMAIL="checkpoint@localhost",
               GIT_COMMITTER_NAME="Bromure", GIT_COMMITTER_EMAIL="checkpoint@localhost")
    if index:
        env["GIT_INDEX_FILE"] = str(index)
    p = subprocess.run(["git", "-c", "core.hooksPath=/dev/null", *args],
                       input=data, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if p.returncode:
        if optional:
            return b""
        raise ValueError(p.stderr.decode(errors="replace")[:500] or "Git operation failed.")
    return p.stdout


def text(*args, **kwargs):
    return git(*args, **kwargs).decode().strip()


def namespace():
    branch = text("symbolic-ref", "-q", "HEAD", optional=True)
    if not branch:
        branch = "detached-" + text("rev-parse", "HEAD")
    scope = str(Path.cwd()) + "\0" + branch
    return "refs/bromure/turns/" + hashlib.sha256(os.fsencode(scope)).hexdigest() + "/"


def entries(prefix):
    rows = text("for-each-ref", "--sort=-refname", "--format=%(refname) %(objectname) %(subject)", prefix)
    return [dict(id=name[len(prefix):], oid=oid, label=label)
            for name, oid, label in (line.split(" ", 2) for line in rows.splitlines())
            if name[len(prefix):].isdigit()]


def snapshot(index):
    if git("ls-files", "-u"):
        raise ValueError("Resolve Git conflicts first.")
    if text("config", "--bool", "core.sparseCheckout", optional=True) == "true":
        raise ValueError("Sparse checkouts are unsupported.")
    # Copy the index to preserve tracked-but-ignored files.
    source = Path(text("rev-parse", "--git-path", "index"))
    if source.exists():
        index.write_bytes(source.read_bytes())
        # Never reuse file stat data from an index with a different mtime.
        # Even a same-size rewrite in this second must be rehashed.
        staged = text("write-tree", index=index)
        index.unlink()
        git("read-tree", staged, index=index)
    else:
        git("read-tree", "--empty", index=index)
    git("add", "-A", "--", ".", index=index)
    if any(line.startswith(b"160000 ") for line in git("ls-files", "-s", "-z", index=index).split(b"\0")):
        raise ValueError("Submodules are unsupported.")
    return text("write-tree", index=index)


def save(prefix, tree, label):
    parent = text("rev-parse", "--verify", "HEAD", optional=True)
    args = ["-p", parent] if parent else []
    oid = text("commit-tree", tree, *args, "-m", label)
    name = prefix + str(time.time_ns())
    git("update-ref", name, oid, "")
    for old in entries(prefix)[50:]:
        git("update-ref", "-d", prefix + old["id"], old["oid"])


def perform(mode, args, gitdir):
    prefix = namespace()
    disabled = gitdir / "bromure-no-turns"
    if mode == "hook":
        event = json.load(sys.stdin)
        name = event.get("hook_event_name") or event.get("hookEventName")
        label = {"UserPromptSubmit": "Before turn", "Stop": "After turn"}.get(name)
        if disabled.exists() or not label:
            return
        if event.get("cwd") and Path(event["cwd"]).resolve() != Path.cwd():
            return
    elif mode == "toggle":
        if disabled.exists():
            disabled.unlink()
        else:
            disabled.touch()
    if mode in ("list", "toggle"):
        return dict(enabled=not disabled.exists(), entries=entries(prefix))
    if mode == "branch" or mode in ("diff", "restore"):
        item = next((e for e in entries(prefix) if e["id"] == args[0] and e["oid"] == args[1]), None)
        if not item:
            raise ValueError("Checkpoint expired or branch changed. Refresh history.")
        oid = item["oid"]
        if mode == "branch":
            branch = "recovered-" + item["id"]
            dest = Path.home() / branch
            if dest.exists() or dest.is_symlink():
                raise ValueError("Recovery directory exists.")
            git("worktree", "add", "-q", "-b", branch, str(dest), oid)
            return dict(folder=branch)
    with tempfile.TemporaryDirectory() as tmp:
        index = Path(tmp) / "index"
        tree = snapshot(index)
        if mode in ("hook", "save"):
            if namespace() != prefix:
                raise ValueError("Branch changed.")
            save(prefix, tree, label if mode == "hook" else "Manual checkpoint")
            return
        diff = ["diff", "--no-color", "--no-ext-diff", "--no-textconv", "--no-renames"]
        if mode == "diff":
            changes = git(*diff, "--stat", "--patch", tree, oid)
            preview = changes[:60000].decode(errors="replace")
            if len(changes) > 60000:
                preview += "\n… preview truncated"
            return dict(tree=tree, preview=preview)
        if mode != "restore" or tree != args[2] or namespace() != prefix:
            raise ValueError("Files or branch changed since preview. Refresh the diff.")
        patch = git(*diff, "--binary", tree, oid)
        if patch:
            # Git refuses overlapping edits, untracked collisions and symlink
            # traversal. The real staging area is deliberately left alone.
            git("apply", "--check", "--index", index=index, data=patch)
            save(prefix, tree, "Before restore")
            git("apply", "--index", "--whitespace=nowarn", index=index, data=patch)


def main():
    os.umask(0o077)
    root = Path(text("rev-parse", "--show-toplevel")).resolve()
    if root == Path.home() or root != Path.cwd():
        raise ValueError("Choose a session at a project repository root.")
    gitdir = Path(text("rev-parse", "--absolute-git-dir"))
    with (gitdir / "bromure-turns.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        result = perform(sys.argv[1], sys.argv[2:], gitdir)
        if result is not None:
            print(json.dumps(result))


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        if sys.argv[1] != "hook":
            sys.exit(str(error))
