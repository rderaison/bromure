"""Replaces the text files git writes for symlinks (core.symlinks=false)
with hardlinks or copies of their targets, in each git checkout given.
SwiftPM's dependency checkouts need it on a machine without symlink rights.
"""
import os, subprocess, sys, shutil
def fix(repo):
    out = subprocess.run(["git", "-C", repo, "ls-files", "-s"], capture_output=True, text=True).stdout
    n = 0
    for line in out.splitlines():
        meta, path = line.split("\t", 1)
        if not meta.startswith("120000"): continue
        p = os.path.join(repo, path)
        if not os.path.isfile(p) or os.path.getsize(p) > 4096: continue
        target = open(p, encoding="utf-8", errors="replace").read().strip()
        src = os.path.normpath(os.path.join(os.path.dirname(p), target))
        if not os.path.exists(src): print("missing target", path, "->", target); continue
        os.chmod(p, 0o666); os.remove(p)
        if os.path.isdir(src): shutil.copytree(src, p)
        else:
            try: os.link(src, p)
            except OSError: shutil.copy2(src, p)
        n += 1
    return n
for r in sys.argv[1:]:
    print(r, fix(r))
