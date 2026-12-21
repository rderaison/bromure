"""Replay OpenShell's end-to-end scenarios against real Bromure workspaces.

OpenShell's own e2e suites (e2e/rust, e2e/python) drive sandboxes through its
gateway and CLI. This module gives the ported scenarios the same primitives on
top of a Bromure Agentic Coding instance: a workspace per policy, commands run
inside it, live policy updates, and host-side upstream servers the workspace
reaches the way an OpenShell sandbox reaches `host.openshell.internal`.

Environment:
  BROMURE_AC        path to the signed bromure-ac binary inside the .app
  CFFIXED_USER_HOME the isolated test instance's home (never the real one)
  E2E_HOST_IP       the Mac's LAN address the guest can reach (default: en0)
"""

from __future__ import annotations

import json
import re
import os
import socket
import subprocess
import threading
import time
import traceback
import urllib.parse
import uuid
from dataclasses import dataclass, field
from typing import Callable

BIN = os.environ.get("BROMURE_AC", "")
HOME = os.environ.get("CFFIXED_USER_HOME", "")
SOCK = os.path.join(HOME, "Library/Application Support/BromureAC/control.sock")


def _host_ip() -> str:
    if os.environ.get("E2E_HOST_IP"):
        return os.environ["E2E_HOST_IP"]
    for iface in ("en0", "en1"):
        out = subprocess.run(["ipconfig", "getifaddr", iface], capture_output=True, text=True).stdout.strip()
        if out:
            return out
    raise RuntimeError("no LAN address; set E2E_HOST_IP")


HOST_IP = _host_ip()
# OpenShell's `host.openshell.internal`: how the workload addresses the host.
# "name" (default) = a nip.io name resolving to the host, like OpenShell's
# host alias; "ip" = the address itself, like OpenShell's docker lane (which
# hands the sandbox the fixture container's bridge IP).
HOST_MODE = os.environ.get("E2E_HOST_MODE", "name")
HOST_NAME = HOST_IP if HOST_MODE == "ip" else HOST_IP.replace(".", "-") + ".nip.io"
# OpenShell's workdir is /sandbox; Bromure's is the workspace home.
WORKDIR = "/home/ubuntu"

# The OpenShell template's filesystem/landlock sections (e2e/python/_BASE_*),
# with /sandbox mapped to the Bromure home.
BASE_SANDBOX = f"""filesystem_policy:
  include_workdir: true
  read_only: [/usr, /lib, /etc, /app, /var/log, /proc, /dev/urandom, /bin]
  read_write: [{WORKDIR}, /tmp, /dev/null]
landlock:
  compatibility: best_effort
"""


def control(method: str, path: str, body: dict | None = None, timeout: int = 30) -> dict:
    args = ["curl", "-s", "-m", str(timeout), "--unix-socket", SOCK, "-X", method, f"http://x{path}"]
    if body is not None:
        args += ["-H", "Content-Type: application/json", "--data-binary", json.dumps(body)]
    out = subprocess.run(args, capture_output=True, text=True).stdout
    try:
        return json.loads(out or "{}")
    except json.JSONDecodeError:
        return {"raw": out}


def cli(*args: str, timeout: int = 120) -> subprocess.CompletedProcess:
    env = dict(os.environ, CFFIXED_USER_HOME=HOME)
    return subprocess.run([BIN, *args], capture_output=True, text=True, timeout=timeout, env=env)


@dataclass
class Result:
    rc: int
    out: str
    err: str

    def __str__(self) -> str:
        return f"rc={self.rc} out={self.out.strip()[:300]!r} err={self.err.strip()[:300]!r}"


def _sandbox_sections(policy: str) -> str:
    """The part of a policy that only applies at VM start: the top-level
    filesystem_policy / landlock / process blocks, as text."""
    blocks: dict[str, list[str]] = {}
    current = None
    for line in policy.splitlines():
        if line and not line[0].isspace() and not line.startswith("#"):
            key = line.split(":", 1)[0].strip()
            current = key if key in ("filesystem_policy", "landlock", "process") else None
        if current:
            blocks.setdefault(current, []).append(line.rstrip())
    return json.dumps({k: "\n".join(v) for k, v in sorted(blocks.items())})


# Bromure's per-provider consent prompts (GitHub, AWS, …) would stop an
# unattended run on a modal; the OpenShell policy is what's under test.
GUARDRAILS_OFF = {k: "off" for k in ("aws", "bitbucket", "digitalOcean", "docker", "github", "gitlab", "kubernetes")}


# The workspaces that failed to come up since the last one that did, by name,
# with why (in order). One that failed isn't booted again (each try waits
# 240 s for the same cause); past the limit of distinct ones, no other is
# booted either: the stage ends in minutes, each case after it naming its own
# workspace's reason, or the first failure's. Counted per workspace: three scenarios of one profile
# that can't boot are one failure, and used to stop every healthy workspace
# after them (Finding: "Three retries of one failed workspace suppress all
# later OpenShell workspaces"). A workspace that comes up clears it.
def _boot_failure_limit(raw: str) -> int:
    """E2E_BOOT_FAILURE_LIMIT: a whole number, at least 1. Zero or less
    passed the limit before any workspace had failed, and every stopped one
    then read the first failure of none: a StopIteration on each case
    instead of a reason (Finding: "Zero boot failure limit raises
    StopIteration for stopped workspaces")."""
    try:
        n = int(raw)
    except ValueError:
        n = 0
    if n < 1:
        raise ValueError(f"E2E_BOOT_FAILURE_LIMIT={raw!r}: must be a whole number of at least 1 -- how many "
                         f"workspaces in a row may fail to come up before the rest aren't booted")
    return n


BOOT_FAILURE_LIMIT = _boot_failure_limit(os.environ.get("E2E_BOOT_FAILURE_LIMIT", "3"))
_BOOT_FAILED: dict[str, str] = {}
# The CLI timed out starting a workspace (`vm ls`, `vm run`, `vm kill`): once
# the breaker is open, nothing more is asked of it until a workspace comes up
# (each case after it waited out the timeout once more, and the stage could
# run out before results.json was written -- Finding: "Open boot breaker
# repeats 120-second vm ls timeouts for every later scenario").
_CLI_HUNG = ""
# How long `vm ls` may take to answer: it lists, it boots nothing.
LS_TIMEOUT = 30


# The names of the workspaces this replay makes (each `Workspace`, and the
# throwaways a scenario module registers): `purge_leftovers` deletes these
# and nothing else -- never a workspace of the user's that merely shares a
# prefix with them (CI runs in the account's own home).
OWN_WORKSPACES: set[str] = set()


def own(name: str) -> str:
    """Registers `name` as one of the replay's workspaces; returns it."""
    OWN_WORKSPACES.add(name)
    return name


class Workspace:
    """One Bromure workspace, reused across scenarios that share its sandbox
    sections (network rules apply live; filesystem/process need a restart)."""

    def __init__(self, name: str):
        self.name = name
        own(name)
        self.policy = ""
        self.sections = None

    def _quoted(self) -> str:
        return urllib.parse.quote(self.name)

    def ensure(self, policy: str, sentry: str = "off", stop_if_running: bool = False) -> None:
        existing = control("GET", f"/profiles/{self._quoted()}?full=1")
        doc = existing.get("profile", existing)
        if not doc.get("name"):
            r = control("POST", "/profiles", {"name": self.name, "tool": "claude", "authMode": "subscription",
                                              "networkPolicy": policy, "kernelSentry": sentry,
                                              "openShellAdvisorMode": "off", "watchdogMode": "alert",
                                              "guardrails": GUARDRAILS_OFF})
            if not r.get("name"):
                raise RuntimeError(f"create {self.name}: {r}")
            self.sections = None
        sections = _sandbox_sections(policy)
        needs_restart = self.sections is not None and sections != self.sections
        self.set_policy(policy)
        self.sections = sections
        self.start(stop_first=needs_restart, stop_if_running=stop_if_running and not needs_restart)

    def set_policy(self, policy: str) -> None:
        doc = control("GET", f"/profiles/{self._quoted()}?full=1")
        doc = doc.get("profile", doc)
        doc["networkPolicy"] = policy
        doc["guardrails"] = GUARDRAILS_OFF
        r = control("PUT", f"/profiles/{self._quoted()}", doc)
        if r.get("ok") is False:
            raise RuntimeError(f"policy rejected: {r.get('error')}")
        self.policy = policy
        time.sleep(1.0)  # let the live update reach the proxy

    def _row(self, line: str) -> bool:
        """Whether a `vm ls` line is this workspace's -- not one whose name
        merely starts with it ("E2E OpenShell" is a prefix of every Creds
        workspace's name, and counted as running whenever one of those was).
        `vm ls` pads NAME to 22 characters and TOOL follows at once (a longer
        name runs straight into it)."""
        return re.search(r"(?:^|\s)" + re.escape(self.name.ljust(22)) + r"(?:claude|codex|grok|kimi|omp|hermes)\b",
                         line) is not None

    def running(self) -> bool:
        out = cli("vm", "ls", timeout=LS_TIMEOUT).stdout
        return any(self._row(line) and " running " in line for line in out.splitlines())

    def start(self, stop_first: bool = False, stop_if_running: bool = False) -> None:
        """Boot the workspace (if it isn't up) and wait until a command runs
        inside it -- stopped first for a restart (`stop_first`), or when it's
        up (`stop_if_running`). Says why when it doesn't: `vm run`'s refusal,
        the state `vm ls` shows, and the last `vm exec`'s answer. Every
        scenario used to wait the full 240 s and report only "never became
        ready", so one workspace that couldn't boot ran the stage into its
        timeout with no cause on record. Every CLI call of it is inside the
        one handler: a hang is kept like any failure, never waited out again
        by the next case."""
        global _CLI_HUNG
        self.refuse_if_tripped()
        try:
            # Past the limit, only one already up is tried, as it is (it boots
            # nothing). A restart is refused before its stop: the kill would
            # leave it down, and the boot after it is what the limit forbids.
            restart = stop_first or stop_if_running
            if len(_BOOT_FAILED) >= BOOT_FAILURE_LIMIT and (restart or not self.running()):
                first, why = next(iter(_BOOT_FAILED.items()))
                raise RuntimeError(f"{self.name} not {'restarted' if restart else 'started'}: "
                                   f"{len(_BOOT_FAILED)} workspaces in a row failed to "
                                   f"come up (first: {first}: {why})")
            if stop_first:
                self.stop()
            if stop_if_running and self.running():
                self.stop()
            self._start()
        except (RuntimeError, subprocess.TimeoutExpired) as e:
            why = str(e)
            if isinstance(e, subprocess.TimeoutExpired):
                _CLI_HUNG = f"{' '.join(map(str, e.cmd[1:3]))} timed out after {e.timeout}s"
                why = f"{self.name} not started: the CLI hung ({_CLI_HUNG})"
                if _BOOT_FAILED:
                    first, reason = next(iter(_BOOT_FAILED.items()))
                    why += f"; {len(_BOOT_FAILED)} workspaces in a row failed to come up (first: {first}: {reason})"
            _BOOT_FAILED[self.name] = (why.splitlines() or [""])[0][:300]
            raise RuntimeError(why) from e
        _BOOT_FAILED.clear()
        _CLI_HUNG = ""

    def refuse_if_tripped(self) -> None:
        """Fails at once, before any CLI call, a workspace that already failed
        to come up, or any once the CLI hung with the breaker open."""
        if self.name in _BOOT_FAILED:
            raise RuntimeError(f"{self.name} not started: it already failed to come up ({_BOOT_FAILED[self.name]})")
        if _CLI_HUNG and len(_BOOT_FAILED) >= BOOT_FAILURE_LIMIT:
            first, why = next(iter(_BOOT_FAILED.items()))
            raise RuntimeError(f"{self.name} not started: {len(_BOOT_FAILED)} workspaces in a row failed to "
                               f"come up (first: {first}: {why}), and the CLI hung ({_CLI_HUNG})")

    def _start(self) -> None:
        if not self.running():
            r = cli("vm", "run", "-d", self.name)
            if r.returncode != 0:
                raise RuntimeError(f"{self.name}: vm run failed (rc={r.returncode}): "
                                   f"{(r.stderr or r.stdout).strip()[:500]}")
        deadline = time.time() + 240
        last = None
        while time.time() < deadline:
            last = self.exec(["/bin/echo", "ready"], timeout=25)
            if last.out.strip() == "ready":
                return
            time.sleep(3)
        raise RuntimeError(f"{self.name} never became ready; vm ls: {self.state_line()!r}; last vm exec: {last}")

    def state_line(self) -> str:
        """This workspace's row in `vm ls` (or what `vm ls` said)."""
        try:
            out = cli("vm", "ls", timeout=30)
        except subprocess.TimeoutExpired:
            return "vm ls timed out"
        rows = [" ".join(l.split()) for l in out.stdout.splitlines() if self._row(l)]
        return rows[0] if rows else f"not listed (rc={out.returncode}) {(out.stderr or out.stdout).strip()[:200]}"

    def stop(self) -> None:
        # A teardown once the CLI hung with the breaker open: not waited out.
        if _CLI_HUNG and len(_BOOT_FAILED) >= BOOT_FAILURE_LIMIT:
            return
        cli("vm", "kill", self.name)
        time.sleep(4)

    def exec(self, argv: list[str], timeout: int = 60) -> Result:
        try:
            p = cli("vm", "exec", self.name, "--", *argv, timeout=timeout + 15)
            return Result(p.returncode, p.stdout, p.stderr)
        except subprocess.TimeoutExpired:
            return Result(-9, "", "timeout")

    def sh(self, script: str, timeout: int = 60) -> Result:
        return self.exec(["bash", "-c", script], timeout=timeout)

    def py(self, code: str, timeout: int = 60) -> Result:
        return self.exec(["python3", "-c", code], timeout=timeout)


# OpenShell credential placeholders (`openShellCredentialPlaceholders` on the
# workspace): the guest's env var holds `openshell:resolve:env:<VAR>` and the
# host proxy resolves it, scoped to the manual token's host / path filters.
PLACEHOLDER_PREFIX = "openshell:resolve:env:"
# The host writes credential env exports into the meta share (api_key.env;
# manual_tokens.env is sourced too in case it is split out). Used only when a
# plain `vm exec` environment does not already carry them.
META_ENV_SOURCE = ('for f in /mnt/bromure-meta/api_key.env /mnt/bromure-meta/manual_tokens.env; do '
                   'if [ -r "$f" ]; then set -a; . "$f" >/dev/null 2>&1; set +a; fi; done; ')


def manual_token(name: str, secret: str, env_var: str, hosts: list[str], paths: list[str] | None = None) -> dict:
    """A workspace `manualTokens` entry (Profile.swift ManualToken). `realValue`
    rides the control-socket PUT and is moved into the secrets blob host-side."""
    return {"id": str(uuid.uuid4()).upper(), "name": name, "realValue": secret, "envVarName": env_var,
            "hostFilters": list(hosts), "pathFilters": list(paths or []), "envVarAliases": [],
            "requireApproval": False}


class CredentialWorkspace(Workspace):
    """A workspace carrying manual-token credentials exposed to the guest as
    OpenShell placeholders. Its own workspace so the credentials never reach
    the other scenarios. Credentials apply at VM start, so every
    `ensure_with_credentials` restarts the VM."""

    def __init__(self, name: str):
        super().__init__(name)
        self.env_source = ""

    def ensure_with_credentials(self, policy: str, tokens: list[dict]) -> None:
        existing = control("GET", f"/profiles/{self._quoted()}?full=1")
        if not existing.get("profile", existing).get("name"):
            r = control("POST", "/profiles", {"name": self.name, "tool": "claude", "authMode": "subscription",
                                              "networkPolicy": policy, "kernelSentry": "off",
                                              "openShellAdvisorMode": "off", "watchdogMode": "alert",
                                              "guardrails": GUARDRAILS_OFF})
            if not r.get("name"):
                raise RuntimeError(f"create {self.name}: {r}")
        doc = control("GET", f"/profiles/{self._quoted()}?full=1")
        doc = doc.get("profile", doc)
        doc["networkPolicy"] = policy
        doc["guardrails"] = GUARDRAILS_OFF
        doc["openShellCredentialPlaceholders"] = True
        # A placeholder sent to an unbound host trips the exfiltration alarm;
        # with the alert on, the VM is paused behind a host modal. The leak is
        # still blocked (451) and logged with the alert off.
        doc["disableExfiltrationAlerts"] = True
        doc["manualTokens"] = tokens
        r = control("PUT", f"/profiles/{self._quoted()}", doc)
        if r.get("ok") is False:
            raise RuntimeError(f"credential workspace rejected: {r.get('error')}")
        stored = control("GET", f"/profiles/{self._quoted()}?full=1")
        stored = stored.get("profile", stored)
        check(stored.get("openShellCredentialPlaceholders") is True,
              f"{self.name}: openShellCredentialPlaceholders did not stick")
        stored_vars = sorted(t.get("envVarName", "") for t in stored.get("manualTokens", []))
        check(stored_vars == sorted(t["envVarName"] for t in tokens),
              f"{self.name}: manualTokens did not stick: {stored_vars}")
        self.policy = policy
        self.sections = _sandbox_sections(policy)
        self.start(stop_if_running=True)

    def check_placeholder_env(self, var: str) -> None:
        """First assertion of every credential scenario: the workload sees the
        OpenShell placeholder in `$VAR`, not the secret. Falls back to sourcing
        the meta share's env files when `vm exec` doesn't carry them."""
        want = PLACEHOLDER_PREFIX + var
        probe = f'printf "%s" "${{{var}:-}}"'
        if self.sh(probe).out == want:
            self.env_source = ""
            return
        r = self.sh(META_ENV_SOURCE + probe)
        check(r.out == want, f"guest ${var} is {r.out[:80]!r} (with the meta env sourced), expected {want!r}")
        self.env_source = META_ENV_SOURCE

    def workload(self, argv: list[str], timeout: int = 120) -> Result:
        """Run argv with the credential env in place; `exec` keeps argv[0] the
        process that connects (binary-scoped policies)."""
        if self.env_source:
            argv = ["bash", "-c", self.env_source + 'exec "$@"', "workload", *argv]
        return self.exec(argv, timeout=timeout)


# ---------------------------------------------------------------- upstreams

class TcpServer:
    """A host-side TCP server on 0.0.0.0 that the workspace reaches at
    HOST_IP / HOST_NAME. `handler(conn, server)` serves one connection."""

    def __init__(self, handler: Callable[[socket.socket, "TcpServer"], None]):
        self.handler = handler
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("0.0.0.0", 0))
        self.sock.listen(64)
        self.port = self.sock.getsockname()[1]
        self.connections = 0
        self.records: list[bytes] = []
        self.lock = threading.Lock()
        self._stop = False
        threading.Thread(target=self._loop, daemon=True).start()

    def _loop(self) -> None:
        while not self._stop:
            try:
                conn, _ = self.sock.accept()
            except OSError:
                return
            with self.lock:
                self.connections += 1
            threading.Thread(target=self._serve, args=(conn,), daemon=True).start()

    def _serve(self, conn: socket.socket) -> None:
        try:
            conn.settimeout(20)
            self.handler(conn, self)
        except Exception:
            pass
        finally:
            try:
                conn.close()
            except OSError:
                pass

    def record(self, data: bytes) -> None:
        with self.lock:
            self.records.append(data)

    def close(self) -> None:
        self._stop = True
        self.sock.close()


def read_http_request(conn: socket.socket) -> bytes | None:
    data = b""
    while b"\r\n\r\n" not in data:
        chunk = conn.recv(65536)
        if not chunk:
            return data or None
        data += chunk
    head, _, rest = data.partition(b"\r\n\r\n")
    length = 0
    for line in head.split(b"\r\n")[1:]:
        k, _, v = line.partition(b":")
        if k.strip().lower() == b"content-length":
            length = int(v.strip())
    while len(rest) < length:
        chunk = conn.recv(65536)
        if not chunk:
            break
        rest += chunk
    return head + b"\r\n\r\n" + rest


def http_response(status: int = 200, body: bytes = b"ok", headers: dict | None = None, close: bool = True) -> bytes:
    h = {"Content-Length": str(len(body)), "Content-Type": "text/plain"}
    if close:
        h["Connection"] = "close"
    h.update(headers or {})
    reason = {200: "OK", 403: "Forbidden", 404: "Not Found"}.get(status, "OK")
    return (f"HTTP/1.1 {status} {reason}\r\n" + "".join(f"{k}: {v}\r\n" for k, v in h.items()) + "\r\n").encode() + body


# ---------------------------------------------------------------- registry

@dataclass
class Case:
    id: str
    fn: Callable
    status: str = "pending"          # pass / fail / n/a / error
    detail: str = ""
    upstream_test: str = ""


CASES: list[Case] = []


def case(id: str, upstream: str = ""):
    def deco(fn):
        CASES.append(Case(id=id, fn=fn, upstream_test=upstream))
        return fn
    return deco


class NotApplicable(Exception):
    """The upstream test exercises an OpenShell product feature Bromure
    doesn't have (gateway API, providers, custom images...)."""


def check(cond: bool, msg: str) -> None:
    if not cond:
        raise AssertionError(msg)


def purge_leftovers() -> list[str]:
    """Deletes the workspaces an earlier run left. CI keeps the app's home
    between builds, so they carried over: on the first start after a new
    base image each was held by the upgrade question, which waits for an
    answer on the Mac's screen, and every case on it failed ("Failed to
    create VM"). A fresh one is cloned from the current base. Only the names
    in OWN_WORKSPACES, exactly; a deletion counts only when the app says
    `ok: true` (an empty or unreadable answer deleted nothing we know of).
    Returns what it removed."""
    gone = []
    for p in control("GET", "/profiles").get("profiles", []):
        name = str(p.get("name", ""))
        if name not in OWN_WORKSPACES:
            continue
        path = f"/profiles/{urllib.parse.quote(name)}"
        r = control("DELETE", path)
        if r.get("ok") is False:   # refused (running): stopped first
            try:
                cli("vm", "kill", name, timeout=60)
            except subprocess.TimeoutExpired:
                pass
            time.sleep(4)
            r = control("DELETE", path)
        if r.get("ok") is True:
            gone.append(name)
        else:
            why = r.get("error") or r.get("raw") or "no answer"
            print(f"[setup] couldn't delete the leftover workspace {name!r}: {str(why)[:200]}", flush=True)
    if gone:
        print(f"[setup] deleted {len(gone)} workspace(s) left by an earlier run: {', '.join(gone)}", flush=True)
    return gone


def run(selected: list[str] | None = None, out_path: str = "results.json") -> int:
    failures = 0
    purge_leftovers()
    for c in CASES:
        if selected and not any(s in c.id for s in selected):
            continue
        t0 = time.time()
        try:
            c.fn()
            c.status = "pass"
        except NotApplicable as e:
            c.status, c.detail = "n/a", str(e)
        except AssertionError as e:
            c.status, c.detail = "fail", str(e)
            failures += 1
        except Exception as e:
            c.status, c.detail = "error", f"{e}\n{traceback.format_exc()[-800:]}"
            failures += 1
        print(f"[{c.status:5}] {c.id} ({time.time() - t0:.0f}s) {c.detail.splitlines()[0] if c.detail else ''}", flush=True)
    with open(out_path, "w") as f:
        json.dump([{k: getattr(c, k) for k in ("id", "status", "detail", "upstream_test")} for c in CASES
                   if not selected or any(s in c.id for s in selected)], f, indent=1)
    return failures
