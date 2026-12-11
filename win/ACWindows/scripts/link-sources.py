"""Assembles the Windows build's sources without symlinks.

ACLinux shares the macOS sources through git symlinks (Sources/ACLinux/_shared
and friends). Windows can't make symlinks without admin rights or Developer
Mode, and git checks them out as text files holding the target path. This
script reads win/ACWindows/sources.json and, for each target, hardlinks every
Linux source (a symlink's target, resolved through git) into
win/ACWindows/<dest>/_linked/ (gitignored). A hardlink is the same file: an
edit through either path edits the original, so shared code stays shared.

A Windows file with the same name as a Linux one replaces it (the Linux file
isn't linked); `exclude` drops Linux files that have no Windows counterpart
yet. Re-run after pulling: it rebuilds every _linked directory.

  python -I win/ACWindows/scripts/link-sources.py
"""
import fnmatch, json, os, shutil, stat, subprocess, sys

HERE = os.path.dirname(os.path.abspath(__file__))
PKG = os.path.dirname(HERE)
REPO = os.path.normpath(os.path.join(PKG, "..", ".."))


def git_symlinks():
    """{repo-relative path: link text} for every symlink git tracks."""
    out = subprocess.run(["git", "-C", REPO, "ls-files", "-s", "-z"], capture_output=True, check=True).stdout
    links = {}
    entries = [e for e in out.split(b"\0") if e]
    blobs = {}
    for e in entries:
        meta, path = e.split(b"\t", 1)
        mode, sha, _ = meta.split(b" ")
        if mode == b"120000":
            blobs[path.decode()] = sha.decode()
    if blobs:
        cat = subprocess.run(["git", "-C", REPO, "cat-file", "--batch"], input="\n".join(blobs.values()).encode() + b"\n",
                             capture_output=True, check=True).stdout
        pos = 0
        texts = []
        while pos < len(cat):
            nl = cat.index(b"\n", pos)
            size = int(cat[pos:nl].split(b" ")[2])
            texts.append(cat[nl + 1:nl + 1 + size].decode())
            pos = nl + 1 + size + 1
        for (path, _), text in zip(blobs.items(), texts):
            links[path] = text
    return links


def resolve(rel, links, depth=0):
    """The real file behind repo-relative `rel`, following git symlinks."""
    if rel in links and depth < 8:
        target = os.path.normpath(os.path.join(os.path.dirname(rel), links[rel])).replace("\\", "/")
        return resolve(target, links, depth + 1)
    return rel


def link(src, dst):
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    try:
        os.link(src, dst)
    except OSError:
        shutil.copy2(src, dst)


def rmtree(p):
    def onerr(func, path, _):
        os.chmod(path, stat.S_IWRITE)
        func(path)
    if os.path.exists(p):
        shutil.rmtree(p, onerror=onerr)


def main():
    cfg = json.load(open(os.path.join(PKG, "sources.json"), encoding="utf-8"))
    links = git_symlinks()
    total = 0
    for name, t in cfg["targets"].items():
        dest = os.path.join(PKG, t["dest"])
        out = os.path.join(dest, "_linked")
        rmtree(out)
        own = set()
        for root, dirs, files in os.walk(dest):
            dirs[:] = [d for d in dirs if d != "_linked"]
            own.update(files)
        excludes = t.get("exclude", [])
        origins = {}
        n = 0
        for src_dir in t["from"]:
            base = os.path.join(REPO, src_dir)
            for root, dirs, files in os.walk(base):
                dirs.sort()
                for f in sorted(files):
                    full = os.path.join(root, f)
                    rel_in = os.path.relpath(full, base).replace("\\", "/")
                    if not any(rel_in.endswith(x) for x in t.get("suffixes", [".swift"])):
                        continue
                    if any(fnmatch.fnmatch(rel_in, x) or fnmatch.fnmatch(f, x) for x in excludes):
                        continue
                    if f in own:
                        continue  # a Windows replacement
                    rel_repo = os.path.relpath(full, REPO).replace("\\", "/")
                    real = os.path.join(REPO, resolve(rel_repo, links))
                    if not os.path.isfile(real):
                        print(f"warning: {rel_repo} -> missing {real}", file=sys.stderr)
                        continue
                    link(real, os.path.join(out, rel_in))
                    origins[rel_in] = resolve(rel_repo, links)
                    n += 1
        if origins:
            with open(os.path.join(out, "origins.json"), "w", encoding="utf-8") as fh:
                json.dump(origins, fh, indent=1, sort_keys=True)
        print(f"{name}: {n} linked, {len(own)} Windows files")
        total += n
    print(f"total {total}")


if __name__ == "__main__":
    main()
