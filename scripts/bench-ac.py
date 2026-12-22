#!/usr/bin/env python3
"""Speed and weight of Bromure Agentic Coding, against a budget.

Usage: scripts/bench-ac.py [path/to/Bromure Agentic Coding.app] [--check] [--json out.json]

Opens the app in an empty home of its own (no VM, no base image, no account),
fills it with 80 fixture sessions, and measures it. --check fails when a figure
is over its budget in scripts/bench-ac-budget.json. Takes about a minute.
Needs a logged-in Mac session. Not measured: typing in a terminal, which
needs a VM. Preferences are shared with an installed copy (macOS keys them
by bundle ID): what changed is put back at the end.
"""
import http.client, json, os, plistlib, re, shutil, signal, socket, statistics, subprocess, sys, tempfile, time, zlib

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DOMAIN = "io.bromure.agentic-coding"
args = [a for a in sys.argv[1:] if not a.startswith("--")]
out = sys.argv[sys.argv.index("--json") + 1] if "--json" in sys.argv else None
if out: args.remove(out)
app = args[0] if args else f"{ROOT}/.build/arm64-apple-macosx/release/Bromure Agentic Coding.app"
binary = f"{app}/Contents/MacOS/bromure-ac"
if subprocess.run(["pgrep", "-x", "bromure-ac"], capture_output=True).stdout:
    sys.exit("Bromure Agentic Coding is running: quit it first (its load would be measured too).")

# Short: a socket's path has 104 bytes at most.
home = tempfile.mkdtemp(prefix="bac-", dir="/tmp")
sock_path = f"{home}/Library/Application Support/BromureAC/control.sock"
env = {**os.environ, "HOME": home, "CFFIXED_USER_HOME": home, "BROMURE_AC_NO_REMOTE": "1", "BROMURE_AC_DEBUG": "1"}


class Conn(http.client.HTTPConnection):
    def __init__(self, timeout=20): super().__init__("x", timeout=timeout)
    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX); self.sock.settimeout(self.timeout); self.sock.connect(sock_path)


def call(method, path, body=None):
    c = Conn(); c.request(method, path, json.dumps(body) if body is not None else None)
    r = c.getresponse(); d = r.read(); c.close()
    return r.status, d


def launch():
    t = time.monotonic()
    p = subprocess.Popen([binary], env=env, stdout=log, stderr=log)
    while time.monotonic() - t < 30:
        try:
            if call("GET", "/health")[0] == 200: return p, (time.monotonic() - t) * 1000
        except OSError: pass
        if p.poll() is not None: sys.exit(f"The app quit ({p.returncode}): {log.name}")
        time.sleep(0.01)
    p.kill(); sys.exit(f"The app never answered: {log.name}")


def quit_app(p):
    p.send_signal(signal.SIGTERM)
    try: p.wait(15)
    except subprocess.TimeoutExpired: p.kill(); p.wait()


def cpu_seconds(pid):
    t = subprocess.run(["ps", "-o", "cputime=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    s = 0.0
    for part in t.split(":"): s = s * 60 + float(part)
    return s


def cpu_percent(pid, seconds):
    a, t = cpu_seconds(pid), time.monotonic()
    time.sleep(seconds)
    return (cpu_seconds(pid) - a) / (time.monotonic() - t) * 100


def footprint_mb(pid):
    t = subprocess.run(["footprint", "-p", str(pid)], capture_output=True, text=True).stdout
    m = re.search(r"Footprint:\s*([\d.]+)\s*(KB|MB|GB)", t)
    return float(m[1]) * {"KB": 1 / 1024, "MB": 1, "GB": 1024}[m[2]] if m else None


def fixture():
    tools = ["claude", "codex", "grok", "kimi"]
    w = [{"name": f"Workspace {i}", "running": i < 6} for i in range(12)]
    s = [{"title": f"Session {i}", "workspace": f"Workspace {i % 12}", "tool": tools[i % 4],
          "state": ["idle", "working", "asleep"][i % 3], "prompt": "Fix the parser"} for i in range(80)]
    path = f"{home}/demo.json"
    json.dump({"workspaces": w, "sessions": s}, open(path, "w"))
    return path


def prefs(): return plistlib.loads(subprocess.run(["defaults", "export", DOMAIN, "-"], capture_output=True).stdout or b"<plist version='1.0'><dict/></plist>")


WINDOWS = """
import CoreGraphics
let pid = Int(CommandLine.arguments[1])!
let all = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
print(all.filter { $0["kCGWindowOwnerPID"] as? Int == pid && $0["kCGWindowLayer"] as? Int == 0 }.count)
"""

log = open(f"{home}/app.log", "w+")
before, running, keep = prefs(), None, False
r = {}
try:
    size = subprocess.run(["du", "-sk", app], capture_output=True, text=True).stdout.split()[0]
    r["app_mb"] = int(size) / 1024
    times = []
    for i in range(3):
        running, ms = launch(); times.append(ms)
        if i < 2: quit_app(running); running = None
    r["launch_ms"] = statistics.median(times)
    code, d = call("POST", "/debug/editor", {"action": "seed-demo", "spec": fixture()})
    if code != 200 or not json.loads(d).get("ok"): sys.exit(f"seed-demo failed: {d.decode()[:400]}")
    time.sleep(5)
    r["memory_mb"] = footprint_mb(running.pid)
    r["idle_cpu_pct"] = cpu_percent(running.pid, 12)
    t = [0.0] * 9
    for i in range(9):
        # Past the shared build. Not asleep: on a quiet Mac the wait would be
        # for the processor to wake up, three times the request itself.
        e = time.monotonic() + 0.45
        while time.monotonic() < e: pass
        a = time.monotonic(); _, d = call("GET", "/state"); t[i] = (time.monotonic() - a) * 1000
    state = json.loads(d)
    if len(state["agentSessions"]) != 80 or len(state["workspaces"]) != 12: sys.exit("The fixture isn't all there.")
    r["windows"] = json.loads(subprocess.run(["swift", "-e", WINDOWS, str(running.pid)], capture_output=True, text=True).stdout or "0")
    r["state_ms"], r["state_kb"] = statistics.median(t), len(d) / 1024
    t, watchers = [], []
    for i in range(3):
        a = time.monotonic(); c = Conn(); c.request("GET", "/state/subscribe")
        f = c.getresponse()
        frame = f.read(int.from_bytes(f.read(4), "big"))
        frame = zlib.decompress(frame[1:], -15) if frame[0] == 1 else frame[1:]   # the whole state, not the stream's opening
        if len(json.loads(frame).get("agentSessions", [])) != 80: sys.exit(f"Not a whole state: {frame[:200]}")
        t.append((time.monotonic() - a) * 1000); watchers.append(c)
    r["reconnect_ms"] = statistics.median(t)
    time.sleep(2)
    r["watched_cpu_pct"] = cpu_percent(running.pid, 12)
except BaseException:
    keep = True
    raise
finally:
    if running: quit_app(running)
    after = prefs()
    for k in after.keys() - before.keys(): subprocess.run(["defaults", "delete", DOMAIN, k], capture_output=True)
    if any(after.get(k) != v for k, v in before.items()):
        subprocess.run(["defaults", "import", DOMAIN, "-"], input=plistlib.dumps(before))
    log.close()
    if keep: print(f"Kept {home}", file=sys.stderr)
    else: shutil.rmtree(home, ignore_errors=True)

budget = json.load(open(f"{ROOT}/scripts/bench-ac-budget.json"))
over = 0
for k, v in r.items():
    b = budget.get(k)
    bad = v is None or (b is not None and v > b)
    over += bad
    print(f"{'✘' if bad else '✔'} {k:16} {'?' if v is None else round(v, 1):>8}   budget {b if b is not None else '—'}")
if out: json.dump(r, open(out, "w"), indent=2)
if "--check" in sys.argv and over: sys.exit(1)
