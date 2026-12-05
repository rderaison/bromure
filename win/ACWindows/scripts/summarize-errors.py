"""Summarizes a `swift build` log: distinct errors (file:line: message), or
error counts per file (`files`). Usage:
  scripts/build.sh 2>&1 > build.log; python -I scripts/summarize-errors.py list 80 [regex] < build.log
"""
import sys, re, collections
txt = sys.stdin.read()
txt = re.sub(r"\x1b\[[0-9;]*m", "", txt)
errs = collections.OrderedDict()
for line in txt.splitlines():
    m = re.match(r"^([A-Za-z]:.*?):(\d+):(\d+): (error|fatal error): (.*)$", line)
    if m:
        f = m.group(1).replace(chr(92), "/").split("/")[-1]
        errs.setdefault(f"{f}:{m.group(2)}: {m.group(5)}", None)
    elif re.match(r"^(error|lld-link: error|Build complete|Build of target)", line):
        errs.setdefault(line[:300], None)
keys = list(errs)
mode = sys.argv[1] if len(sys.argv) > 1 else "list"
if mode == "files":
    c = collections.Counter(k.split(":")[0] for k in keys if ".swift:" in k or ".c:" in k)
    for f, n in c.most_common(): print(n, f)
else:
    lim = int(sys.argv[2]) if len(sys.argv) > 2 else 80
    pat = sys.argv[3] if len(sys.argv) > 3 else None
    if pat: keys = [k for k in keys if re.search(pat, k)]
    print(len(keys), "distinct")
    for k in keys[:lim]: print(k[:250])
