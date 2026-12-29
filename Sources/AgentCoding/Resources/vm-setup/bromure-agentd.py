#!/usr/bin/python3 -u
"""Bromure AC consolidated headless daemon — runs inside the guest VM.

This ONE python3 process replaces the entire X11 session that used to be
started by the host-generated ~/.xinitrc + ~/.bromure-tab-agent.sh. There is
no X server, no openbox, no kitty and no spice-vdagent any more: the terminal
is headless (tmux only) and the host attaches to it over the shell-agent's
vsock pty channel. bromure-agentd runs as user `ubuntu` under a systemd unit
with Restart=always, started after /mnt/bromure-meta (virtiofs, host-writable)
mounts.

Design
------
* Every long-lived job is a *service*: a callable run inside a supervised
  daemon thread. If a service raises, the supervisor logs it and restarts it
  with a 1s→5s capped backoff. One crashing thread never kills the process.
* Signal handlers are installed ONCE, on the main thread, in main() — never
  inside a service (signal.signal only works on the main thread).
* One-shot startup tasks (MTU, CA install, docker proxy, timezone, …) run
  once, each wrapped in try/except so a failure is non-fatal.
* Logging goes to stderr AND (best-effort) /mnt/bromure-outbox/agentd.log via
  a single lock-guarded helper, tagged with a per-service name.
* Hot upgrade: main() hashes its own source at startup; a watcher thread
  re-hashes the staged copy on mtime change and os._exit(0) (systemd
  respawns) when it differs. The shell-agent request protocol also carries an
  optional "agentVersion"; a mismatch exits after the request completes.

Wire protocols, vsock ports, file paths and retry/pool patterns are preserved
byte-for-byte from the five agents this daemon absorbs (shell-agent.py,
bromure-vm-bridge.py, claude-token-agent.py, codex-token-agent.py,
loopback-relay-agent.py). The tab engine is a behaviour-exact port of
Profile.swift's tabAgentContent (roster_loop, command_loop, worktree helpers,
session lifecycle + reboot detection). The macOS host parses tabs.txt and the
outbox markers, so their formats must not drift.

Section index
-------------
  §0  Imports & constants
  §1  Logging + service supervisor
  §2  Self-hash / hot-upgrade support
  §3  shell-agent   (vsock 5800 guest-initiated pool; exec + pty + views)
  §4  vm-bridge     (127.0.0.1:65534 + unix sockets → host vsock MITM)
  §4b vsock relay   (/tmp/bromure-vsock.sock → host vsock, for the sandbox)
  §5  claude-token  (vsock 8446, ~/.claude/.credentials.json)
  §6  codex-token   (vsock 8447, ~/.codex/auth.json)
  §7  loopback-relay(vsock 5010, OAuth callback relay)
  §8  Tab engine    (tmux session, roster_loop, command_loop, worktrees)
  §9  Session tasks (MTU, CA, resume-watcher, docker, binfmt, tz, ip, shares)
  §10 main()        (env, one-shot tasks, thread launch, supervise)
"""

# BROMURE_AGENTD_EARLY: this agent knows the early start (the image's unit
# starts it from the meta share; it waits for the boot gate itself, and takes
# the home the early root setup mounted). The image's launcher and
# early-root.sh look for this name in the agent the host staged: one from an
# older host doesn't have it, and gets what its own unit gave it instead (see
# _LAUNCHER_CONTENT). Kept in the file's first lines: the search stops here.

# ─────────────────────────────── §0 Imports & constants ────────────────────
import base64
import errno
import fcntl
import functools
import glob
import hashlib
import itertools
import ipaddress
import json
import os
import shlex
import pty
import re
import select
import shutil
import signal
import socket
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile
import termios
import threading
import time
import traceback
import uuid

# See _UNIT_CONTENT: python children ignore the user site-packages too.
os.environ["PYTHONNOUSERSITE"] = "1"


def _ensure_utf8_locale():
    """tmux sanitizes what it prints for a client whose locale isn't UTF-8
    (the first of LC_ALL, LC_CTYPE, LANG that is set): a folder named in
    another script came back as "________-1004-2143" in the roster, and
    every transcript lookup keyed by that path missed. Every tmux and shell
    this daemon runs inherits a UTF-8 character type."""
    for k in ("LC_ALL", "LC_CTYPE", "LANG"):
        v = os.environ.get(k)
        if v:
            if "utf-8" in v.lower() or "utf8" in v.lower():
                return
            if k == "LC_ALL":
                os.environ["LC_ALL"] = "C.UTF-8"
                return
            break
    os.environ["LC_CTYPE"] = "C.UTF-8"


_ensure_utf8_locale()

# The well-known CID for the macOS host under VZ. Overridable ONLY so the
# two-incarnation boot can be tested inside a guest: nothing can bind CID 2 from
# in here, so without this hook the "does agentd actually open its shell
# connection after the strict restart" question is untestable -- which is exactly
# the question that went unanswered for a round. Unset in production.
HOST_CID = int(os.environ.get("BROMURE_HOST_CID", "2"))

# vsock ports (unchanged from the absorbed agents)
SHELL_VSOCK_PORT = 5800
HTTP_PROXY_VSOCK_PORT = 8443
SSH_AGENT_VSOCK_PORT = 8444
AWS_CREDS_VSOCK_PORT = 8445
LLM_ENGINE_VSOCK_PORT = 8446
CLAUDE_TOKEN_PORT = 8446
CODEX_TOKEN_PORT = 8447
LOOPBACK_VSOCK_PORT = 5010

# local listeners bridged to the host
def _read_proxy_port():
    """The port the cooperative HTTP proxy listens on this boot. The host
    decides it (the meta share's proxy_port, the same value proxy.env
    points at): 65534 on a fresh boot — far from ports people run things
    on, and above the kernel's ephemeral range — or the legacy 8080 when a
    workspace resumes a snapshot taken under an older daemon."""
    try:
        with open("/mnt/bromure-meta/proxy_port") as f:
            n = int(f.read().strip())
            if 1 <= n <= 65535:
                return n
    except (OSError, ValueError):
        pass
    return 65534


HTTP_PROXY_TCP_PORT = _read_proxy_port()
SSH_AGENT_UNIX_PATH = "/tmp/bromure-agent.sock"
AWS_CREDS_UNIX_PATH = "/tmp/bromure-aws-creds.sock"
LLM_ENGINE_TCP_PORT = 11434

# shell-agent pool
POOL_SIZE = 4
MAX_REQUEST_SIZE = 10 * 1024 * 1024  # 10 MB
# The host refuses a shell-channel response this large (AutomationServer's
# `exchangeJSON`): one past it is never sent.
MAX_RESPONSE_SIZE = 50 * 1024 * 1024
# What a captured command's stdout and stderr keep at most, the two together
# (`_drain`, `_CaptureBudget`). agentd is unconfined and serves every shell and
# tab: a command printing without end must not take its memory. Two transcript
# windows (2 x 24 MB, the chat's largest read) fit.
CAPTURE_LIMIT = 48 * 1024 * 1024
# How long a capture waits, once its command has exited, for the rest of the
# output when it has no deadline of its own. Whatever still holds the pipe
# then is a child the command left behind (`sleep 60 &`): its readers are
# stopped rather than kept blocked for as long as it lives.
CAPTURE_EXIT_GRACE = 10.0
# Most entries a file-browser listing returns (`_file_op` "list"): a directory
# the workload filled with a million names must not become a million objects.
FILE_LIST_MAX = 100000
# What each stream keeps of its own before drawing on the shared budget.
CAPTURE_RESERVE = 64 * 1024

# paths
# Overridable for the same reason as HOST_CID above: the two-incarnation boot is
# only testable if a test can point agentd at a throwaway meta share. Unset in
# production, where systemd supplies a fixed environment.
META = os.environ.get("BROMURE_META", "/mnt/bromure-meta")
OUTBOX = "/mnt/bromure-outbox"
AGENTD_LOG = os.path.join(OUTBOX, "agentd.log")
TMUX_S = "bromure"

# --- OpenShell sandbox (filesystem_policy / landlock / process) ------------
# The host stages this file whenever the workspace's OpenShell policy has any of
# those sections, or the kernel sentry is on. Its absence is the only thing that
# needs checking: with no file, every hook below returns immediately and the
# workspace behaves exactly as it did before any of this existed.
OPENSHELL_SPEC = os.path.join(META, "openshell-sandbox.json")
SANDBOX_RUN_DIR = os.environ.get("BROMURE_RUN_DIR", "/run/bromure-sandbox")
SANDBOX_STATUS = os.path.join(SANDBOX_RUN_DIR, "status.json")
SANDBOX_CTL = os.path.join(SANDBOX_RUN_DIR, "ctl.sock")
# bromure-sentryd's own status (`sentry`: waiting / running / unavailable / off).
SENTRY_STATUS = os.path.join(SANDBOX_RUN_DIR, "sentry.json")
# The loader runs in its own unit, never inline in a root script with a short
# timeout: for a kernel the host has no module staged for yet it waits for one
# (up to BROMURE_SENTRY_WAIT_S), then may build one here (apt + make, minutes).
SENTRY_UNIT = "bromure-sentryd"
# The longest that can take: its wait, then apt and make at 900 s each.
SENTRY_SETTLE_S = 45 + 900 + 900 + 60
_SANDBOX = {}          # the applied status, or {} when there is no sandbox


def openshell_requested():
    return os.path.exists(OPENSHELL_SPEC)


# A transient unit gets systemd's environment, not agentd's. In production that
# is exactly right — nothing is overridden. But it also meant the two-incarnation
# boot could not be tested, because the supervisor a test starts would read the
# real meta share instead of the throwaway one. Propagating only the BROMURE_*
# overrides that are actually set keeps production byte-identical.
_OVERRIDE_ENV = ("BROMURE_META", "BROMURE_RUN_DIR", "BROMURE_STRICT_DONE",
                 "BROMURE_WORKSPACE_USER", "BROMURE_AGENTD_PID", "BROMURE_AGENTD_UNIT",
                 "BROMURE_SANDBOXD_NO_POWEROFF", "BROMURE_HOSTS_FILE",
                 "BROMURE_HOST_CID", "BROMURE_SENTRY_PORT",
                 "BROMURE_SENTRY_NO_LOCKDOWN", "BROMURE_BRIDGE_PREAMBLE")


def _systemd_setenv_args():
    return ["--setenv=%s=%s" % (name, os.environ[name])
            for name in _OVERRIDE_ENV if name in os.environ]


def _systemd_setenv():
    return " ".join(shlex.quote(a) for a in _systemd_setenv_args())


def _plain_setenv():
    """The same overrides as `K=V`, for `env` rather than `systemd-run`.

    `--setenv=K=V` is systemd-run's spelling and `env` does not understand it:
    passing one to `env` makes it treat the whole thing as a command name and
    fail. That is how the sentry silently never started in the boot test -- the
    branch ran, `env` exited, and nothing said so because the whole script is
    `>/dev/null 2>&1`.
    """
    return " ".join(shlex.quote(a) for a in _plain_setenv_args())


def _plain_setenv_args():
    return ["%s=%s" % (name, os.environ[name])
            for name in _OVERRIDE_ENV if name in os.environ]


def _load_sandbox_status():
    global _SANDBOX
    try:
        with open(SANDBOX_STATUS) as f:
            _SANDBOX = json.load(f)
    except (OSError, ValueError):
        _SANDBOX = {}
    return _SANDBOX


def _tmux_argv():
    """How to reach the tmux server.

    Under a sandbox the server lives on a socket in a directory agentd cannot
    write (root:bromure-tmux 0771 — see bromure-sandboxd), so agentd can connect
    but can never create a server there. Every tmux invocation in this file goes
    through here, because a tmux CLIENT will happily start a server itself for
    any command carrying CMD_STARTSERVER, and one such call against a dead
    server would be an UNSANDBOXED server on the sandbox's own socket.
    """
    socket_path = _SANDBOX.get("tmux_socket")
    return ["tmux", "-S", socket_path] if socket_path else ["tmux"]


# bromure-sandboxd's APT_DEADLINE_S (1800) + APT_STOP_GRACE_S (120), and a margin.
APT_REPLY_WAIT_S = 1800 + 120 + 60


def _sandbox_ctl_request(request, timeout=20.0):
    """One JSON request to bromure-sandboxd; its reply, or None. The reply may
    be larger than one recv (an install's output), so read to the newline."""
    try:
        c = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        c.settimeout(timeout)
        c.connect(SANDBOX_CTL)
        c.sendall((json.dumps(request) + "\n").encode())
        data = b""
        while b"\n" not in data:
            chunk = c.recv(65536)
            if not chunk:
                break
            data += chunk
        c.close()
        return json.loads(data.decode("utf-8").strip() or "{}")
    except (OSError, ValueError) as e:
        log("sandbox", "ctl %s: %s" % (request.get("op"), e))
        return None


def _sandbox_ctl(op, timeout=20.0):
    """Ask bromure-sandboxd to do something. Returns its reply, or None.

    agentd structurally cannot start the tmux server itself; this is how it asks
    the one process that can. The supervisor checks the peer with SO_PEERCRED,
    so being agentd is proven by the kernel rather than asserted here.
    """
    try:
        c = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        c.settimeout(timeout)
        c.connect(SANDBOX_CTL)
        c.sendall((json.dumps({"op": op}) + "\n").encode())
        data = c.recv(65536)
        c.close()
        return json.loads(data.decode("utf-8").strip() or "{}")
    except (OSError, ValueError) as e:
        log("sandbox", "ctl %s: %s" % (op, e))
        return None


# Hardening for every `git` agentd runs, sandbox or not. A repository the agent
# controls can turn almost any git invocation into an exec through its own
# config: core.fsmonitor, core.hooksPath, core.sshCommand, diff.external,
# smudge/clean filters, credential helpers. Under a sandbox those now run
# confined (see _ws_run); these flags are the second line, and they are cheap
# enough to apply unconditionally.
_GIT_SAFE_FLAGS = [
    "-c", "core.fsmonitor=",
    "-c", "core.hooksPath=/dev/null",
    "-c", "protocol.file.allow=never",
    "-c", "core.sshCommand=/bin/false",
    "-c", "diff.external=",
    "-c", "credential.helper=",
]
_GIT_SAFE_ENV = {
    "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_TERMINAL_PROMPT": "0",
    "GIT_ASKPASS": "/bin/false",
    "GIT_ALLOW_PROTOCOL": "file",
}


# What a network git call (a review's fetch) may be told to use. Never `file`
# or `ext`: see `_ws_run`.
_GIT_NETWORK_PROTOCOLS = frozenset(("https", "ssh"))
# All a network git call keeps of agentd's environment.
_GIT_NETWORK_ENV_KEEP = frozenset((
    "PATH", "HOME", "USER", "LOGNAME", "LANG", "LC_ALL", "LC_CTYPE", "TMPDIR",
    "HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy",
    "NO_PROXY", "no_proxy", "ALL_PROXY", "all_proxy",
))


class SandboxRoutingError(RuntimeError):
    """`_ws_run` was asked for something it cannot route into the sandbox.

    Raised, not logged. A log line is how this would be found out after an
    incident; an exception is how the author of the call site finds out on the
    first run of their own test. Anything that genuinely must run unconfined
    says so explicitly through `_run_unconfined`, which is grep-able.
    """


def _run_unconfined(args, reason, **kwargs):
    """Run a command OUTSIDE the sandbox, on purpose, with the reason recorded.

    The only legitimate uses are commands whose input does not come from
    workspace content. Every call is a decision someone has to be able to find,
    so: named function, mandatory reason, logged once when a sandbox is active.
    """
    if _SANDBOX.get("control_socket"):
        log("sandbox", "running unconfined by design (%s): %s"
            % (reason, " ".join(args[:3])))
    return subprocess.run(_harden_argv(args), **kwargs)


# "The sandbox could not run this", as distinct from 127, "the command was not
# found". A support log has to be able to tell those apart without guessing, and
# for two rounds it could not: both were 127 with empty stdout and stderr.
SANDBOX_REFUSED_EXIT = 126


def _sandbox_reason(reply):
    """Why the supervisor did not run it. Never empty, never None."""
    if reply is None:
        return ("no reply from the supervisor and no error to report -- see the "
                "agentd journal")
    return reply.get("reason") or "the supervisor refused without giving a reason"


# CA trust for the SANDBOXED non-interactive exec path.
#
# `task_install_ca` delivers `_CA_TRUST_ENV` through `/etc/profile.d` and
# `/etc/environment`, which covers login shells and PAM sessions -- so every pane
# and every `bash -l` has it. A `vm exec` confined by the supervisor reads
# **neither**: `_sanitize_env` builds the child's environment from a fixed set,
# deliberately, so nothing leaks in. Until now the only thing that put the CA
# paths there was the prelude sourcing `$META/proxy.env`.
#
# OpenShell-policy workspaces no longer get proxy env vars -- which is correct and
# matches upstream -- and with proxy.env gone the CA paths went with it. The
# system trust store still covers OpenSSL clients (`curl`, `git`), so the failure
# is partial and therefore worse: **node** (its own bundle) and **python-requests**
# (certifi) would fail certificate validation against the transparent MITM, in
# non-interactive execs only, while the same command in a pane worked. That is the
# shape of a bug nobody attributes correctly.
#
# So the CA paths are delivered explicitly, and independently of any proxy.
_CA_TRUST_FOR_EXEC = None


def _ca_trust_for_exec():
    """The CA-trust vars whose files actually exist. Cached; never partial-nonsense.

    A var pointing at a file that is not there is worse than an absent one:
    `REQUESTS_CA_BUNDLE` naming a missing path makes requests raise rather than
    fall back, so this filters on existence instead of asserting a layout.
    """
    global _CA_TRUST_FOR_EXEC
    if _CA_TRUST_FOR_EXEC is None:
        _CA_TRUST_FOR_EXEC = {
            key: value for key, value in _CA_TRUST_ENV.items()
            if os.path.exists(value)
        }
    return _CA_TRUST_FOR_EXEC


def _harden_argv(args):
    """Insert git's safety flags right after the `git` word."""
    if args and os.path.basename(args[0]) == "git":
        return [args[0], *_GIT_SAFE_FLAGS, *args[1:]]
    return list(args)


def _ws_run(args, capture_output=False, text=True, timeout=None, cwd=None,
            check=False, git_protocols=None, **kwargs):
    """Run a command that touches WORKSPACE CONTENT.

    Without a sandbox this is `subprocess.run`, unchanged.

    With one, it goes through bromure-sandboxd's `exec` op so the command runs
    as a member of the sandboxed tree. That matters because agentd is
    unconfined: every `git -C <workdir> …` here is a command whose behavior a
    repository the agent controls can redirect (hooks, filters, fsmonitor), and
    running those unconfined would make agentd a deputy for exactly the code the
    sandbox exists to contain.

    `capture_output`, `stdout` and `stderr` are supported. Anything else, when a
    sandbox is active, **raises `SandboxRoutingError` and does not execute** —
    fail closed. Two earlier versions of this got it wrong in the same
    direction: the first fell back to unconfined silently, the second logged and
    still ran. Both meant a future call site passing an ordinary keyword would
    have run workspace content outside the ruleset, which is the exact failure
    this function exists to prevent. Refusing is the only version where the
    person who introduces the problem is the person who sees it.

    Without a sandbox there is nothing to route, so every keyword passes through
    to `subprocess.run` as before.
    """
    args = _harden_argv(args)
    env = dict(kwargs.pop("env", None) or {})
    stdout = kwargs.pop("stdout", None)
    stderr = kwargs.pop("stderr", None)
    if args and os.path.basename(args[0]) == "git":
        env.update(_GIT_SAFE_ENV)
        # `_GIT_SAFE_ENV` pins GIT_ALLOW_PROTOCOL to `file`, which is right for
        # every LOCAL git call here and fatal for a network one. Measured:
        #
        #   GIT_ALLOW_PROTOCOL=file git fetch --quiet origin
        #   fatal: transport 'https' not allowed          (exit 128)
        #
        # so a `fetch` routed through this function was refused by git before it
        # reached the network. The opt-in is a NAMED argument rather than letting
        # the caller's env win, because the caller's env losing to the hardening
        # is the behaviour that protects every other call site -- and because
        # `git_protocols=` is grep-able, which "it works if you set the right
        # variable" is not.
        #
        # The list REPLACES `file`, never adds to it. GIT_ALLOW_PROTOCOL is a
        # whitelist that overrides `protocol.file.allow=never`, so keeping
        # `file` in a network fetch's set let the repository's own config run
        # a program: `remote.origin.uploadpack=<script>` on a file origin, or
        # an `url.file://….insteadOf=https://…` rewrite of an https one, both
        # exec'd locally (measured on git 2.43). `ext` (arbitrary command
        # execution) and `file` are refused outright.
        if git_protocols:
            allowed = git_protocols.split(":")
            if not allowed or any(p not in _GIT_NETWORK_PROTOCOLS for p in allowed):
                raise ValueError("git_protocols may only name %s, not %r"
                                 % ("/".join(sorted(_GIT_NETWORK_PROTOCOLS)), git_protocols))
            env["GIT_ALLOW_PROTOCOL"] = git_protocols
    # The caller's own values win: this supplies a default, it does not override.
    for key, value in _ca_trust_for_exec().items():
        env.setdefault(key, value)

    if kwargs and _SANDBOX.get("control_socket"):
        raise SandboxRoutingError(
            "cannot route %s into the sandbox: unsupported argument(s) %s. "
            "Either add support in _ws_run, or -- if this command genuinely "
            "must not be confined -- call _run_unconfined(args, reason=...)."
            % (args[:2], ", ".join(sorted(kwargs))))
    # FAIL CLOSED in the window before the supervisor has published.
    #
    # Everything below this point assumes "no control socket" means "no sandbox
    # was asked for". In a workspace that DID ask for one, it can also mean "not
    # up yet" -- and the fallback would then run workspace git unconfined, which
    # is the single thing this function exists to prevent. All seven of today's
    # call sites are reached either over the shell channel (which
    # `sandbox_gate()` holds) or from automation after boot, so none of them hit
    # this; the point is that the guarantee stops depending on that remaining
    # true for the next call site somebody adds.
    #
    # `openshell_requested()` ONLY, and the wider version was tried and was
    # wrong. Including `strict_sandbox_requested()` looked more consistent --
    # the same condition `sandbox_gate()` uses -- but a strict-only workspace
    # has no supervisor ROUTE to wait for: `sandbox_gate()` deliberately
    # short-circuits its supervisor check when no filesystem policy was asked
    # for, so `_SANDBOX` is legitimately never loaded there and confinement
    # comes from agentd's own `confine_self`, not from the exec op. The wider
    # condition therefore refused every `vm exec` in the two strict-only boot
    # cases -- twelve failures, measured, in "strict only (revocation, no
    # spec)" and "strict + network-only policy".
    #
    # So: refuse only when a filesystem policy was asked for, which is exactly
    # when `_SANDBOX` is supposed to be populated and a missing control socket
    # really does mean "not up yet".
    if not _SANDBOX.get("control_socket") and openshell_requested():
        raise SandboxRoutingError(
            "cannot route %s into the sandbox: this workspace asked for one and "
            "the supervisor has not published its control socket yet. Running "
            "it unconfined is the failure this function exists to prevent. Wait "
            "on sandbox_gate() first, or move the call after the supervisor is "
            "up -- and if the command genuinely must not be confined, say so "
            "through _run_unconfined(args, reason=...)." % (args[:2],))
    if not _SANDBOX.get("control_socket"):
        # A network git call gets the git-safety variables and the few it
        # needs to reach the network, not agentd's whole environment (any
        # GIT_* there — GIT_SSH_COMMAND, GIT_CONFIG_* — would undo the flags).
        if git_protocols:
            run_env = {k: v for k, v in os.environ.items() if k in _GIT_NETWORK_ENV_KEEP}
        else:
            run_env = dict(os.environ)
        run_env.update(env)
        # A plain capture keeps its output to CAPTURE_LIMIT, as the confined
        # path below does (`subprocess.run` would hold all of it).
        if capture_output and stdout is None and stderr is None and not kwargs:
            return _run_captured(args, text=text, timeout=timeout, cwd=cwd, check=check,
                                 env=run_env if env else None)
        return subprocess.run(args, capture_output=capture_output, text=text,
                              timeout=timeout, cwd=cwd, check=check,
                              stdout=stdout, stderr=stderr,
                              env=run_env if env else None, **kwargs)

    def _sink(requested, fallback_pipe, merge_into=None):
        """(child_fd, read_fd) for one output stream."""
        if requested is None or requested is subprocess.PIPE or capture_output:
            return fallback_pipe
        # subprocess's own markers are negative ints, not descriptors:
        # `os.dup(DEVNULL)` raised EBADF before the supervisor was asked, so
        # every sandboxed call passing `_DEVNULL` (the review base fetch, its
        # `_commit_exists`, worktree checks) died, taking its thread along.
        if requested == subprocess.DEVNULL:
            return os.open(os.devnull, os.O_WRONLY), None
        if requested == subprocess.STDOUT and merge_into is not None:
            return os.dup(merge_into), None
        if isinstance(requested, int) and requested >= 0:
            return os.dup(requested), None
        if hasattr(requested, "fileno"):
            return os.dup(requested.fileno()), None
        return fallback_pipe

    out_r, out_w = os.pipe()
    err_r, err_w = os.pipe()
    out_child, out_read = _sink(stdout, (out_w, out_r))
    err_child, err_read = _sink(stderr, (err_w, err_r), merge_into=out_child)
    if out_child is not out_w:
        os.close(out_w)
        os.close(out_r)
    if err_child is not err_w:
        os.close(err_w)
        os.close(err_r)
    devnull = os.open(os.devnull, os.O_RDONLY)
    # The pipes are read WHILE the supervisor runs the command. Read after its
    # reply, a command writing more than a pipe holds (64 KiB) blocked on the
    # write, never exited, so the supervisor never replied: every confined
    # command with a large output timed out with 126 -- a session's chat could
    # never load a real transcript under a sandbox (an unconfined run is
    # `subprocess.run`, which reads as it waits).
    budget = _CaptureBudget(CAPTURE_LIMIT)
    out_reader = _drain_async(out_read, budget) if out_read is not None else None
    err_reader = _drain_async(err_read, budget) if err_read is not None else None
    deadline = None if timeout is None else time.monotonic() + timeout
    try:
        reply = _sandbox_exec(args, cwd=cwd, env=env,
                              fds=[devnull, out_child, err_child],
                              timeout=timeout)
    finally:
        for fd in (out_child, err_child, devnull):
            try:
                os.close(fd)
            except OSError:
                pass
    # The command is done; a child it left behind can still hold the pipes.
    out, err = _collect_after_exit((out_reader, err_reader), deadline)
    if out is None or err is None:
        raise subprocess.TimeoutExpired(args, timeout if timeout is not None else CAPTURE_EXIT_GRACE)
    stdout, out_cut = out
    stderr, err_cut = err
    # A command the supervisor refused, or one whose confined child died before
    # `execvpe`, produced a bare 127 with empty output. On the first
    # `run_as_user: sandbox` workspace that made every command look like
    # "command not found" when the real answer was a home the workload could not
    # enter -- so the supervisor's reason now lands on the caller's stderr, which
    # is where anyone debugging a failed command is already looking.
    if reply is None or not reply.get("ok"):
        # 126, not 127, and the difference is for whoever reads a support log at
        # 2am: 127 is the command not being found, which is the caller's problem;
        # 126 is "the sandbox could not run it", which is ours. They were the same
        # number, with empty output, for two rounds of a shipping blocker.
        code = SANDBOX_REFUSED_EXIT
        reason = _sandbox_reason(reply)
        detail = "bromure sandbox: cannot run %s: %s\n" % (args[0], reason)
        log("sandbox", "exec refused (%d): %s: %s"
            % (SANDBOX_REFUSED_EXIT, args[:2], reason))
        stderr = stderr + detail.encode()
    else:
        code = int(reply.get("exit", 127))
    if text:
        stdout = stdout.decode("utf-8", "replace")
        stderr = stderr.decode("utf-8", "replace")
    result = subprocess.CompletedProcess(args, code, stdout, stderr)
    # Output past CAPTURE_LIMIT was dropped: callers that ship it say so.
    result.truncated = out_cut or err_cut
    if check and code != 0:
        raise subprocess.CalledProcessError(code, args, stdout, stderr)
    return result


def _exec_response_bytes(response):
    """An exec reply, encoded; one the host would refuse (MAX_RESPONSE_SIZE)
    becomes an error saying so, not a reply that fails the whole channel
    exchange. Measured before it is built: JSON escaping can grow output that
    fit CAPTURE_LIMIT sixfold (a NUL is `\\u0000`), and building that to find
    out held a gigabyte."""
    return _shell_reply_bytes(response, lambda: {
        "stdout": "",
        "stderr": "bromure: the command's output is too large to return "
                  "(over %d MiB as JSON)\n" % (MAX_RESPONSE_SIZE >> 20),
        "exit_code": -1,
        "truncated": True,
    })


def _shell_reply_bytes(response, too_large):
    """`response` as the shell channel sends it, or `too_large()` when its
    JSON would reach MAX_RESPONSE_SIZE (the host refuses it). Never builds the
    oversized text: `_json_size` counts it a slice at a time and stops at the
    limit."""
    if _json_size(response, MAX_RESPONSE_SIZE) >= MAX_RESPONSE_SIZE:
        return json.dumps(too_large()).encode("utf-8")
    return json.dumps(response).encode("utf-8")


# How much of a string `_json_size` escapes at once: at most 12 bytes a
# character come out (an astral one as two \\u escapes), so 12 MB at a time.
_JSON_SIZE_SLICE = 1024 * 1024


def _json_size(obj, limit):
    """len(json.dumps(obj)) -- default separators, ASCII escaping -- without
    building it; once the count passes `limit` it stops and returns more than
    `limit`. Strings are escaped a slice at a time with json's own escaper,
    so the count is exact and the escaped text never exists whole."""
    if isinstance(obj, str):
        total = 2
        for i in range(0, len(obj), _JSON_SIZE_SLICE):
            total += len(_json_escape(obj[i:i + _JSON_SIZE_SLICE])) - 2
            if total > limit:
                return total
        return total
    if isinstance(obj, dict):
        total = 2 + max(0, 2 * (len(obj) - 1))            # {} and ", "
        for k, v in obj.items():
            key = k if isinstance(k, str) else json.dumps(k) if not isinstance(k, bool) else str(k).lower()
            total += _json_size(str(key), limit - total) + 2   # ": "
            if total > limit:
                return total
            total += _json_size(v, limit - total)
            if total > limit:
                return total
        return total
    if isinstance(obj, (list, tuple)):
        total = 2 + max(0, 2 * (len(obj) - 1))
        for v in obj:
            total += _json_size(v, limit - total)
            if total > limit:
                return total
        return total
    return len(json.dumps(obj))


_json_escape = json.encoder.encode_basestring_ascii


def _run_captured(args, text=True, timeout=None, cwd=None, check=False, env=None):
    """`subprocess.run(args, capture_output=True, …)`, with stdout and stderr
    kept to CAPTURE_LIMIT together (`_drain`); `.truncated` says some was dropped.
    Decodes as the confined path does (UTF-8, invalid bytes replaced)."""
    out_r, out_w = os.pipe()
    err_r, err_w = os.pipe()
    try:
        # A session of its own: on a timeout the whole group goes, including
        # what it left running in the background (`sleep 60 &` holding the
        # pipes), not just a shell that has already exited.
        p = subprocess.Popen(args, stdout=out_w, stderr=err_w, cwd=cwd, env=env,
                             start_new_session=True)
    except BaseException:
        for fd in (out_r, err_r):
            os.close(fd)
        raise
    finally:
        os.close(out_w)
        os.close(err_w)
    budget = _CaptureBudget(CAPTURE_LIMIT)
    out_reader = _drain_async(out_r, budget)
    err_reader = _drain_async(err_r, budget)
    deadline = None if timeout is None else time.monotonic() + timeout

    def left():
        return None if deadline is None else max(0.0, deadline - time.monotonic())
    try:
        p.wait(timeout=left())
        # Its output ends when the last writer goes (a child it left behind
        # can hold the pipe): within the same deadline.
        out, err = _collect_after_exit((out_reader, err_reader), deadline)
        if out is None or err is None:
            raise subprocess.TimeoutExpired(args, timeout if timeout is not None else CAPTURE_EXIT_GRACE)
    except subprocess.TimeoutExpired:
        # As `subprocess.run`: kill it and raise -- its whole group, and the
        # readers stopped either way (a child that left the group can still
        # hold the pipes): no thread or descriptor outlives the request.
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except OSError:
            pass
        p.kill()
        p.wait()
        out_reader.cancel()
        err_reader.cancel()
        raise
    (stdout, out_cut), (stderr, err_cut) = out, err
    if text:
        stdout = stdout.decode("utf-8", "replace")
        stderr = stderr.decode("utf-8", "replace")
    result = subprocess.CompletedProcess(args, p.returncode, stdout, stderr)
    result.truncated = out_cut or err_cut
    if check and p.returncode != 0:
        raise subprocess.CalledProcessError(p.returncode, args, stdout, stderr)
    return result


def _collect_after_exit(readers, deadline):
    """The readers' results once the command has exited: within its deadline
    (at least half a second, for what was still in the pipe), or
    CAPTURE_EXIT_GRACE without one. A reader still blocked then -- something
    left behind holds its pipe -- is stopped, and both results are None."""
    if deadline is None:
        end = time.monotonic() + CAPTURE_EXIT_GRACE
    else:
        end = max(deadline, time.monotonic() + 0.5)
    results = []
    for reader in readers:
        if reader is None:
            results.append((b"", False))
            continue
        results.append(reader(max(0.0, end - time.monotonic())))
    if any(r is None for r in results):
        for reader in readers:
            if reader is not None:
                reader.cancel()
        return None, None
    return results[0], results[1]


def _drain_async(fd, budget=None):
    """Start reading `fd` to EOF on a thread; the returned call waits for it
    and gives `_drain`'s (bytes, truncated). `result(timeout)` gives None if
    the reading isn't done by then; `result.cancel()` stops the reading (the
    thread ends and closes `fd` within a poll interval) and waits for it."""
    box = {}
    stop = threading.Event()
    t = threading.Thread(target=lambda: box.__setitem__("data", _drain(fd, budget=budget, stop=stop)),
                         daemon=True)
    t.start()

    def result(timeout=None):
        t.join(timeout)
        if t.is_alive():
            return None
        return box.get("data", (b"", False))

    def cancel():
        stop.set()
        t.join()
    result.cancel = cancel
    return result


# How often a stoppable `_drain` looks up from a pipe nobody writes to.
_DRAIN_POLL_MS = 250


class _CaptureBudget(object):
    """What a command's two streams may keep between them, past each one's
    CAPTURE_RESERVE: each up to CAPTURE_LIMIT on its own held twice that."""

    def __init__(self, total):
        self._left = total
        self._lock = threading.Lock()

    def take(self, n):
        """Up to `n` more bytes: how many may be kept."""
        with self._lock:
            n = min(n, self._left)
            self._left -= n
            return n


def _drain(fd, limit=None, budget=None, stop=None):
    """Read `fd` to EOF: (its first `limit` bytes -- fewer if a `budget`
    shared with the command's other stream runs out first -- and whether
    there was more).

    Past the limit (CAPTURE_LIMIT) the rest is still read, and dropped: the
    writer must never block on a full pipe (see `_ws_run`), and agentd must
    never hold what a command prints without end. With `stop`, it also ends
    once that is set, even with a writer still holding the pipe.
    """
    if limit is None:
        limit = CAPTURE_LIMIT
    chunks = []
    kept = 0
    truncated = False
    poller = None
    if stop is not None:
        poller = select.poll()
        poller.register(fd, select.POLLIN | select.POLLHUP | select.POLLERR)
    try:
        while True:
            if poller is not None:
                if stop.is_set():
                    break
                if not poller.poll(_DRAIN_POLL_MS):
                    continue
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            room = max(limit - kept, 0)
            if budget is not None:
                # Its first CAPTURE_RESERVE bytes are its own: a short error
                # on stderr survives a stdout that took the whole budget.
                own = min(room, len(chunk), max(CAPTURE_RESERVE - kept, 0))
                room = own + budget.take(min(room, len(chunk)) - own)
            if len(chunk) > room:
                truncated = True
                chunk = chunk[:room]
            if chunk:
                chunks.append(chunk)
                kept += len(chunk)
    except OSError:
        pass
    finally:
        try:
            os.close(fd)
        except OSError:
            pass
    return b"".join(chunks), truncated


class _SandboxPty(object):
    """An interactive shell running inside the sandbox on a pty agentd owns.

    agentd allocates the pty and keeps the master, exactly as `pty.fork` would
    have left it; only the slave crosses to the supervisor, which makes it the
    child's controlling terminal. So the bridging code below is unchanged and
    the shell is confined.
    """

    def __init__(self, argv, slave_fd, cwd=None):
        self.returncode = None
        self._done = threading.Event()
        duped = os.dup(slave_fd)

        def _run():
            try:
                reply = _sandbox_exec(argv, cwd=cwd, env={"TERM": "xterm-256color"},
                                      fds=[duped], pty=True)
                if reply and reply.get("ok"):
                    self.returncode = int(reply.get("exit", 127))
                else:
                    self.returncode = SANDBOX_REFUSED_EXIT
                    reason = _sandbox_reason(reply)
                    log("sandbox", "pty refused (%d): %s: %s"
                        % (SANDBOX_REFUSED_EXIT, argv[:2], reason))
                    # The pane is the only place the user is looking, so the
                    # reason has to be visible THERE and not only in the journal.
                    try:
                        os.write(duped, ("\r\nbromure sandbox: this pane could "
                                         "not start: %s\r\n" % reason).encode())
                    except OSError:
                        pass
            finally:
                try:
                    os.close(duped)
                except OSError:
                    pass
                self._done.set()

        threading.Thread(target=_run, daemon=True).start()

    def poll(self):
        return self.returncode if self._done.is_set() else None

    def wait(self, timeout=None):
        self._done.wait(timeout)
        return self.returncode


class _WsProcess(object):
    """The little that agentd needs from a Popen for a long-running workspace
    command: a pid for the log line and a wait(). The supervisor owns the real
    process, so the pid here is its, not ours."""

    def __init__(self, argv, cwd, env, stdout_fd):
        self.pid = -1
        self.returncode = None
        self._done = threading.Event()
        devnull = os.open(os.devnull, os.O_RDONLY)
        out = stdout_fd if stdout_fd is not None else os.open(os.devnull, os.O_WRONLY)

        def _run():
            try:
                reply = _sandbox_exec(argv, cwd=cwd, env=env,
                                      fds=[devnull, out, out])
                if reply and reply.get("ok"):
                    self.returncode = int(reply.get("exit", 127))
                else:
                    self.returncode = SANDBOX_REFUSED_EXIT
                    reason = _sandbox_reason(reply)
                    log("sandbox", "popen refused (%d): %s: %s"
                        % (SANDBOX_REFUSED_EXIT, argv[:2], reason))
                    try:
                        os.write(out, ("bromure sandbox: cannot run %s: %s\n"
                                       % (argv[0], reason)).encode())
                    except OSError:
                        pass
            finally:
                for fd in (devnull, out):
                    try:
                        os.close(fd)
                    except OSError:
                        pass
                self._done.set()

        threading.Thread(target=_run, daemon=True).start()

    def wait(self, timeout=None):
        self._done.wait(timeout)
        return self.returncode


def _ws_popen(args, cwd=None, env=None, stdout=None, stderr=None, stdin=None):
    """Popen for a long-running workspace command; sandboxed when there is one."""
    args = _harden_argv(args)
    env = dict(env or {})
    for key, value in _ca_trust_for_exec().items():
        env.setdefault(key, value)
    if not _SANDBOX.get("control_socket"):
        return subprocess.Popen(args, cwd=cwd, stdin=stdin, stdout=stdout,
                                stderr=stderr,
                                env=(dict(os.environ, **env) if env else None))
    fd = None
    if stdout is not None and hasattr(stdout, "fileno"):
        try:
            fd = os.dup(stdout.fileno())
        except OSError:
            fd = None
    return _WsProcess(args, cwd, env, fd)


def _confined_env(env, pty):
    """The environment a confined command runs with. A non-interactive one
    (the host's `vm exec`, a workspace command) also gets $TMUX naming the
    sandbox's tmux server, as tmux gives its own panes: the host's commands
    run a bare `tmux` (tab liveness, captures, the transcript a tab pinned),
    and under a sandbox there is no server on the default socket -- every
    such command failed, and a session's chat never found its transcript.
    Not for a pty: an interactive shell's `tmux attach` would refuse to nest."""
    env = dict(env or {})
    socket_path = _SANDBOX.get("tmux_socket")
    if not pty and socket_path and "TMUX" not in env:
        env["TMUX"] = "%s,0,0" % socket_path
    return env


def _sandbox_exec(argv, cwd=None, env=None, fds=(), pty=False, timeout=None):
    """Hand argv and its descriptors to the supervisor. Blocks until it exits."""
    try:
        c = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        c.settimeout(timeout if timeout else None)
        c.connect(SANDBOX_CTL)
        payload = json.dumps({"op": "exec", "argv": list(argv),
                              "cwd": cwd, "env": _confined_env(env, pty),
                              "pty": bool(pty)}).encode()
        socket.send_fds(c, [payload], list(fds))
        data = b""
        while b"\n" not in data:
            chunk = c.recv(65536)
            if not chunk:
                break
            data += chunk
        c.close()
        return json.loads(data.decode("utf-8").strip() or "{}")
    except (OSError, ValueError) as e:
        # The REASON travels, rather than being logged here and dropped. The one
        # failure that cost two rounds was `connect()` returning EACCES on
        # ctl.sock, and this line is where that errno used to die: the caller got
        # `None`, turned it into exit 127 with empty output, and every command in
        # the workspace looked like "command not found".
        log("sandbox", "exec %s: %s" % (argv[:2], e))
        return {"ok": False,
                "reason": "no reply from the supervisor: %s (%s)"
                          % (e, SANDBOX_CTL)}


_SANDBOX_READY = threading.Event()


# bromure-sandboxd's hard-sentry hold lasts at most this (SENTRY_SETTLE_S),
# plus a margin for the supervisor to start the server after it.
_SENTRY_HOLD_MAX_S = 45 + 900 + 900 + 60 + 60


def _sentry_held():
    """bromure-sandboxd is holding the workload for a required sentry. Read
    fresh each time: a cached status would hold forever once it said so."""
    return bool(_load_sandbox_status().get("sentry_hold"))


def sandbox_gate(timeout=90.0, through_sentry_hold=False):
    """Block until the sandbox is in place, for anything that touches the
    workspace. Returns (ok, reason).

    Round 7 moved the shell service ahead of the session work so a hung sandbox
    step could not cost the host its only way into the VM. That was right, and it
    opened a window: on the second boot, `vm exec` answered at **uptime 4.4 s**,
    before the root script had run — so host commands were served unconfined,
    with sudo still present, and `bash -lc` sourced whatever the previous
    session's agent had left in `~/.bashrc` (the home is persistent). The
    confused deputy of DESIGN.md §1.5, through a timing window rather than a
    missing route.

    So the connection is still accepted immediately — health and status answer
    at once, and the host can always see the VM — but anything that runs
    workspace content waits here. If the sandbox never arrives, the caller is
    told why and NEVER falls back to running it unconfined.

    **It waits for what was actually requested, and nothing else.** The first
    version waited unconditionally for a supervisor, which made a **strict-only**
    workspace — `strict_sandbox: true`, no `filesystem_policy`, no `process`, no
    sentry — permanently unusable: the host stages no `openshell-sandbox.json`,
    so no supervisor runs (correctly), so `tmux_socket` never appears, so every
    exec answered `rc 75, sandbox unavailable … (still starting)` forever. That
    is the plain Phase-4 strict sandbox that predates all of this work, and it
    was dead on every boot.

    The two conditions are independent:

    * **strict requested** → wait for the revocation, because before it this
      process still has sudo and so would anything it execs;
    * **a spec staged** → wait for the supervisor, because that is the only thing
      that creates one. No spec, no supervisor, nothing to wait for — and the
      commands then run exactly as they did before any of this existed:
      unconfined by Landlock, under the revoked privileges.

    Waiting for attestd is deliberately NOT a condition. It reports; it does not
    confine. Gating execs on it would turn an observability outage into a
    workspace outage, and `STRICT_DONE` plus `strict.json` already answer the
    question attestd would only be relaying.
    """
    if not openshell_requested() and not strict_sandbox_requested():
        return True, None
    if _SANDBOX_READY.is_set():
        return True, None

    # A hard-sentry hold (Finding CWE-670, "Hard-sentry hold fails unattended
    # boots at 180s while the module is still loading"): the supervisor
    # publishes its socket paths before the sentry settles but serves no
    # workload until it does, so a published `tmux_socket` isn't a server
    # yet — waited out here instead of refused with 126 by the supervisor.
    # An interactive attach (a terminal pane) waits through the whole hold,
    # which the supervisor bounds itself; anything else keeps `timeout`.
    started = time.time()
    deadline = started + timeout
    strict_ok = supervisor_ok = False
    held = False
    while time.time() < deadline or (through_sentry_hold and held
                                      and time.time() < started + _SENTRY_HOLD_MAX_S):
        strict_ok = (not strict_sandbox_requested()) or strict_sandbox_applied()
        held = openshell_requested() and _sentry_held()
        supervisor_ok = (not openshell_requested()
                         or (not held
                             and bool(_SANDBOX.get("tmux_socket")
                                      or _load_sandbox_status().get("tmux_socket"))))
        if strict_ok and supervisor_ok:
            _SANDBOX_READY.set()
            return True, None
        if _STRICT_UNAPPLIED:
            return False, "the strict sandbox could not be applied"
        time.sleep(0.25)
    # Name the half that is missing. "still starting" on its own sent a whole
    # round looking at the wrong daemon.
    waiting_for = []
    if held:
        waiting_for.append("the kernel sentry to load (requirement: hard)")
    if not strict_ok:
        waiting_for.append("the strict revocation (%s)" % STRICT_DONE)
    if not supervisor_ok and not held:
        waiting_for.append("the sandbox supervisor (%s)"
                           % (_SANDBOX.get("degraded_reason")
                              or _SANDBOX.get("server_error") or "no status yet"))
    return False, ("the sandbox did not come up within %.0fs: still waiting for %s"
                   % (timeout, " and ".join(waiting_for) or "an unknown condition"))


def ensure_sandbox_server(reason="", timeout=20.0):
    """Make sure a sandboxed tmux server exists, asking the supervisor if not.

    Returns True when a server is available. Never creates one: under a sandbox
    that is the supervisor's exclusive job, and agentd could not do it anyway.
    """
    if not openshell_requested():
        return True
    if not _SANDBOX.get("tmux_socket"):
        _load_sandbox_status()
    if not _SANDBOX.get("tmux_socket"):
        return False
    if _has_session():
        return True
    deadline = time.time() + timeout
    # Asked again while the deadline lasts: a start that loses to another one
    # in flight (the hard-sentry settle starting the server at the same
    # moment) is answered once that one is done — a one-shot ask returned
    # False, and create_session then never sent session_ready.
    while True:
        reply = _sandbox_ctl("start")
        if reply is not None and reply.get("ok"):
            break
        if _has_session():
            return True
        if time.time() >= deadline:
            log("sandbox", "supervisor would not start a server%s: %s"
                % (" (%s)" % reason if reason else "",
                   (reply or {}).get("reason", "no reply")))
            return False
        time.sleep(1.0)
    _load_sandbox_status()
    while time.time() < deadline:
        if _has_session():
            return True
        time.sleep(0.2)
    return _has_session()
# New shells (the initial window + plain new-tab) open here. Without an
# explicit -c, tmux windows inherit the server's start directory, which
# under systemd is "/" — so pin it to the user's home.
HOME = os.path.expanduser("~")

# token-agent validators
ACCESS_FAKE_PREFIX = "sk-ant-oat01-brm-"
REFRESH_FAKE_PREFIX = "sk-ant-ort01-brm-"
JWT_SIG_FAKE_MARKER = "brm-cdX-sig"
REFRESH_FAKE_MARKER = "brm-cdX-rfs"

CLAUDE_CREDS_PATH = os.path.expanduser("~/.claude/.credentials.json")
CODEX_CREDS_PATH = os.path.expanduser("~/.codex/auth.json")

# loopback-relay ("<port>\n", "UDP\n", or "<ipv4>:<port>\n" — the last form is
# how the host's Kubernetes load balancer reaches a NodePort from a node VM)
MAX_PORT_HEADER = 32

# hot-upgrade
UPGRADE_POLL_SECONDS = 3.0

# ASCII Unit Separator (0x1f) — the worktree-registry + roster read delimiter.
US = "\x1f"


# ─────────────────────── §1 Logging + service supervisor ───────────────────
_LOG_LOCK = threading.Lock()
# Set true once we are shutting down (SIGTERM/SIGINT), so services stop looping.
_RUNNING = threading.Event()
_RUNNING.set()


def log(tag, *parts):
    """Unified logger: timestamp + service tag to stderr AND the outbox log.

    Best-effort on the file (the outbox is a virtiofs mount that may not be
    ready or may be read-only); stderr always gets it (journald captures it
    for the systemd unit).
    """
    msg = " ".join(str(p) for p in parts)
    line = "%s [%s] %s" % (time.strftime("%H:%M:%S"), tag, msg)
    with _LOG_LOCK:
        try:
            print(line, file=sys.stderr, flush=True)
        except Exception:
            pass
        try:
            with open(AGENTD_LOG, "a") as f:
                f.write(line + "\n")
        except Exception:
            pass


def supervise(name, target, backoff_start=1.0, backoff_max=5.0):
    """Run `target` forever, restarting it on crash with capped backoff.

    Each service body is expected to loop internally; if it returns or raises
    we treat that as a crash and restart (after backoff on a raise, promptly on
    a clean return). The backoff resets after a service survives >30s, so a
    service that crashes once then runs fine doesn't stay penalised.
    """
    backoff = backoff_start
    while _RUNNING.is_set():
        started = time.time()
        try:
            target()
            # Clean return: services are meant to loop forever, so a return is
            # unexpected but not an error — restart promptly.
            log(name, "service returned; restarting")
            backoff = backoff_start
        except Exception:
            uptime = time.time() - started
            log(name, "crashed:\n" + traceback.format_exc())
            if uptime > 30:
                backoff = backoff_start
            time.sleep(backoff)
            backoff = min(backoff * 2, backoff_max)
            continue
        if not _RUNNING.is_set():
            break
        time.sleep(backoff_start)


def start_service(name, target):
    """Spawn a supervised daemon thread for a service body."""
    t = threading.Thread(
        target=supervise, args=(name, target), name=name, daemon=True)
    t.start()
    return t


# ─────────────────────── §2 Self-hash / hot-upgrade support ─────────────────
def _sha256_of_file(path):
    """Full sha256 hex of a file, or None if unreadable."""
    try:
        h = hashlib.sha256()
        with open(path, "rb") as f:
            for chunk in iter(lambda: f.read(65536), b""):
                h.update(chunk)
        return h.hexdigest()
    except OSError:
        return None


# The daemon's own source hash, computed once in main(). A module-level default
# keeps the value defined for the import-smoke test (which never calls main()).
SELF_HASH = None


def compute_self_hash():
    """Hash this file's own source (`__file__`). Stored in SELF_HASH."""
    global SELF_HASH
    SELF_HASH = _sha256_of_file(os.path.abspath(__file__))
    return SELF_HASH


def upgrade_watcher():
    """Stat the staged source every 3s; on mtime change, rehash and, if the
    content differs from the running hash, log "upgrade: <old8>→<new8>" and
    os._exit(0) so systemd (Restart=always) respawns from the new source.

    The staged path is this very file (__file__); the host overwrites it in
    place on the meta share / home when a new agentd ships.
    """
    path = os.path.abspath(__file__)
    try:
        last_mtime = os.stat(path).st_mtime
    except OSError:
        last_mtime = None
    while _RUNNING.is_set():
        time.sleep(UPGRADE_POLL_SECONDS)
        try:
            mtime = os.stat(path).st_mtime
        except OSError:
            continue
        if mtime == last_mtime:
            continue
        last_mtime = mtime
        new_hash = _sha256_of_file(path)
        if new_hash and SELF_HASH and new_hash != SELF_HASH:
            log("upgrade", "upgrade: %s→%s" % (SELF_HASH[:8], new_hash[:8]))
            os._exit(0)


# ─────────────────── §3 shell-agent (vsock 5800, guest-initiated pool) ──────
# Provides remote shell execution from the host over vsock port 5800.
# Length-prefixed JSON protocol:
#   Request:  [u32be len][{"cmd": "...", "timeout": 30}]
#   Response: [u32be len][{"stdout": "...", "stderr": "...", "exit_code": 0}]
# Interactive requests ({"interactive": true, "cols": N, "rows": N}) switch the
# connection to the framed pty protocol. Two flavors:
#   - {"cmd": "..."} — run the command (or a login shell) on a fresh pty.
#   - {"view": "<id>", "window": <idx>} — host terminal view: attach a tmux
#     session *grouped* with `bromure` so N host views can show N windows.
#
# Guest-initiated connection pool: open N vsock connections proactively; when
# the host sends a command, execute it; after each command open a replacement.
#
# Optional protocol extension: a request may carry "agentVersion"; if present
# and != this daemon's self-hash, the request is served normally and then the
# process exits(0) so systemd respawns from the (already-staged) new source.

# Interactive PTY framing (both directions):
#   [1 byte type][4 byte BE length][payload]
#   type 0 = data (raw tty bytes), 1 = resize (payload: u16be cols, u16be rows),
#   2 = exit (guest→host; payload: i32be exit code), 3 = stdin EOF (host→guest).
FRAME_DATA = 0
FRAME_RESIZE = 1
FRAME_EXIT = 2
FRAME_EOF = 3


def _recv_exact(sock, n):
    """Read exactly n bytes from socket."""
    data = b""
    while len(data) < n:
        chunk = sock.recv(n - len(data))
        if not chunk:
            return None
        data += chunk
    return data


def _frame(ftype, payload=b""):
    return bytes([ftype]) + struct.pack(">I", len(payload)) + payload


def _set_winsize(fd, rows, cols):
    try:
        fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
    except OSError:
        pass


def _terminal_graphics_enabled():
    """Host-staged opt-in marker: `defaults write io.bromure.agentic-coding
    terminal.allowGraphics -bool YES` on the Mac. Absent = default deny."""
    return os.path.exists("/mnt/bromure-meta/terminal-graphics-enabled")


def _view_attach_command(view, window, size_passive=False):
    """Build the tmux attach command for a host terminal view.

    Each view gets its own session *grouped* with `bromure` (shared windows,
    independent current-window) — two clients on the same session would mirror
    one active window, which is exactly what a grid must not do.
    destroy-unattached reaps the view session when the host detaches; the
    grouped windows (the real tabs) are untouched. status goes off because the
    host draws its own chrome. allow-passthrough follows the host's
    terminal-graphics setting (default OFF): raw guest escapes — kitty
    graphics above all — must not reach the host surface unless the operator
    opted in, since guest-controlled bytes rendering host-side is attack
    surface + UI spoofing. The host's ghostty config mirrors the same
    setting with image-storage-limit = 0.
    """
    name = "view-" + re.sub(r"[^A-Za-z0-9-]", "", str(view))[:32]
    if name == "view-":
        name = "view-" + os.urandom(4).hex()
    passthrough = "on" if _terminal_graphics_enabled() else "off"
    # `_tmux_argv()`, NOT a bare "tmux". Under a spec the server listens on the
    # supervisor's socket; a bare `tmux` inside the sandbox looks for
    # /tmp/tmux-1000/default instead, so `has-session -t bromure` fails and this
    # command `exit 1`s before printing a byte -- the host then retries an empty
    # window forever. Measured inside the sandbox cgroup: no TMUX in the
    # environment, `has-session` exit 1, "error connecting to
    # /tmp/tmux-1000/default".
    #
    # `_tmux_argv`'s own docstring already claimed "every tmux invocation in
    # this file goes through here". It was not true of this function, and the
    # claim is what stopped anyone looking.
    tm = " ".join(shlex.quote(a) for a in _tmux_argv())
    tmux = (
        "exec " + tm
        + " set-option -g allow-passthrough " + passthrough + " \\;"
        # set-clipboard on is safe now that tmux mouse is off (no tmux-side
        # copy happens on selection) — it just lets a program's own OSC 52
        # copy reach the macOS clipboard.
        " set-option -s set-clipboard on \\;"
        " set-window-option -g aggressive-resize on \\;"
        # size_passive: attach with the ignore-size client flag, so this view
        # cannot influence the shared window's size until the host grants it
        # authority (refresh-client -f '!ignore-size' — done only for the
        # surface the user is actively working in). Keeps a background side's
        # relayouts/reattaches from resizing windows under the active side.
        # tmux ignores the flag while NO unflagged client exists, so a lone
        # attach behaves exactly as before.
        # -A: view names are now stable across reattaches (the host derives
        # them), so a quick respawn can race the dying client's
        # destroy-unattached reap — attach to the leftover session instead of
        # failing on "duplicate session".
        " new-session -A -t bromure -s " + name
        + (" -f ignore-size" if size_passive else "") + " \\;"
        " set-option destroy-unattached on \\;"
        " set-option status off \\;"
        # mouse OFF: tmux does not capture the mouse, so a plain drag is
        # ghostty's own native selection (macOS-like — select never copies,
        # ⌘C copies). The wheel scrolls tmux history through the user-keys
        # bridge bound in create_session (the client pins the surface to the
        # alternate screen, so there is no host-side scrollback to scroll).
        # tmux still forwards mouse events to apps that request them
        # (Claude/vim), so TUI clicks keep working.
        " set-option mouse off"
    )
    if window is not None:
        try:
            tmux += " \\; select-window -t :%d" % int(window)
        except (TypeError, ValueError):
            pass
    # The bromure session normally exists (the boot terminal creates it); cover
    # the race/headless case so the view never lands on an error.
    #
    # Under a sandbox the `|| tmux new-session` fallback is REMOVED. This string
    # runs in agentd's tree, OUTSIDE the sandbox, so that fallback was a way to
    # create an unsandboxed server on the sandbox's own socket — an escape, not a
    # convenience. agentd calls ensure_sandbox_server() before handing this to a
    # pty, so by the time it runs the session exists; if it somehow does not,
    # failing is the correct outcome.
    if openshell_requested():
        return tm + " has-session -t bromure 2>/dev/null || exit 1; " + tmux
    # -c HOME, as create_session does: this runs from agentd, whose working
    # directory is /, and without it the session's first shell opened there.
    return (
        tm + " has-session -t bromure 2>/dev/null"
        " || " + tm + " new-session -d -s bromure -c " + shlex.quote(HOME) + "; " + tmux
    )


# Set once the boot's session step (create_session) has run, whatever came
# of it.
_SESSION_STEP_DONE = threading.Event()


def _wait_session_step(timeout=15.0):
    """A host view attached before the boot created the session: wait for
    that step rather than create the session here. The shell answers before
    the session exists (seconds before, on a first boot: the Claude Code
    nudge sweep runs in between), and a session made by the attach's
    fallback started its first shell ahead of that sweep. Bounded: if the
    step never ends, the attach's fallback still gives the view a session.
    Not under a sandbox, where the attach creates nothing."""
    if openshell_requested() or _SESSION_STEP_DONE.is_set():
        return
    t0 = time.monotonic()
    done = _SESSION_STEP_DONE.wait(timeout)
    ms = (time.monotonic() - t0) * 1000
    if done:
        log("shell", "a view attached before the session existed; waited %.0f ms" % ms)
    else:
        log("shell", "a view attached before the session existed, and the boot "
                     "hasn't made it after %.0f ms; going on" % ms)


class _PtyInput:
    """What the host typed that the pty hasn't taken yet."""
    LIMIT = 1024 * 1024

    def __init__(self):
        self.pending = bytearray()
        self.eof = False
        self.line_open = False   # the last byte written left a line unfinished

    @property
    def full(self):
        return len(self.pending) >= self.LIMIT

    def flush(self, master):
        self._write(master)
        if self.eof and not self.pending:
            self.eof = False
            self.pending += self._eof_keys(master)
            self._write(master)

    def _write(self, master):
        try:
            while self.pending:
                n = os.write(master, self.pending[:65536])
                self.line_open = self.pending[n - 1] not in b"\r\n"
                del self.pending[:n]
        except BlockingIOError:
            pass
        except OSError:
            self.pending.clear()

    def _eof_keys(self, master):
        """End of input, as a terminal says it: its EOF character, twice after
        an unfinished line (the first only hands that line over). Nothing for
        a program that took the terminal raw: it would read a plain Ctrl-D."""
        try:
            attrs = termios.tcgetattr(master)
        except (OSError, termios.error):
            return b""
        if not attrs[3] & (termios.ICANON | termios.ISIG):
            return b""
        char = attrs[6][termios.VEOF]
        return char * 2 if self.line_open else char


def _run_interactive(vsock_sock, req):
    """Allocate a pty, run the command on it, and bridge it to the vsock."""
    cmd = req.get("cmd", "")
    if req.get("view"):
        # A host attach is a legitimate reason to need a server. Ask the
        # supervisor for one before building a command that assumes it exists.
        ensure_sandbox_server("host attach")
        _wait_session_step()
        cmd = _view_attach_command(req["view"], req.get("window"),
                                   bool(req.get("sizePassive")))
    cols = int(req.get("cols", 80) or 80)
    rows = int(req.get("rows", 24) or 24)

    # ONE argv for both spawn paths.
    #
    # Source proxy.env so curl/pip/npm see the MITM proxy, then run the command
    # (or a login shell). `bash -li` makes the default shell interactive so
    # .bashrc runs; `-lc` runs an explicit command with the login environment.
    #
    # NB: no `exec` prefix — it would replace the shell with the first word of a
    # compound command (`a; b; c`) and drop the rest.
    #
    # Built once, above the branch, because the two paths MUST launch the same
    # thing and the last version of this had them diverge: the sandboxed spawn
    # was never written at all.
    if cmd:
        wrapped = (
            "if [ -r %s/proxy.env ]; then "
            "set -a; . %s/proxy.env; set +a; fi; " % (META, META) + cmd
        )
        argv = ["/bin/bash", "-lc", wrapped]
    else:
        argv = ["/bin/bash", "-li"]

    # BOTH bound before the try, on every path. The `finally` below reads them,
    # and this function previously bound only `pid` while the `finally` branched
    # on `proc` -- so every interactive session ended in
    # `NameError: name 'proc' is not defined`, and in a workspace with a spec
    # the attach failed outright. No terminal could attach, in any workspace
    # with an active spec, for many rounds.
    proc = None
    pid = None

    if openshell_requested():
        # Sandboxed. agentd allocates the pty and keeps the master, exactly as
        # `pty.fork` would have left it; only the SLAVE crosses to the
        # supervisor, which makes it the child's controlling terminal. So the
        # pumping below is identical and the shell is confined -- which is the
        # whole point: a `pty.fork` here would run `tmux attach` outside the
        # sandbox against the sandbox's own socket.
        master, slave = pty.openpty()
        proc = _SandboxPty(argv, slave)
        # `_SandboxPty` dups the slave in its constructor, before its thread
        # starts, so closing ours now is safe -- and necessary, or the pty never
        # reports hangup when the shell exits.
        try:
            os.close(slave)
        except OSError:
            pass
    else:
        pid, master = pty.fork()
        if pid == 0:
            # Child: stdin/stdout/stderr are the pty slave.
            try:
                os.environ.setdefault("TERM", "xterm-256color")
                os.execvp(argv[0], argv)
            except Exception:
                pass
            os._exit(127)

    # Parent: pump pty master <-> vsock until the child exits or the host hangs up.
    # Neither side blocks a write: a program that echoes a large paste fills
    # both ways at once, and this thread is the only one draining either.
    _set_winsize(master, rows, cols)
    os.set_blocking(master, False)
    buf = b""
    keys = _PtyInput()
    shown = bytearray()   # frames the host hasn't taken yet
    try:
        while True:
            try:
                rlist, wlist, _ = select.select(
                    ([] if len(shown) >= keys.LIMIT else [master])
                    + ([] if keys.full else [vsock_sock]),
                    ([master] if keys.pending else []) + ([vsock_sock] if shown else []), [])
            except (OSError, ValueError):
                break
            if vsock_sock in wlist:
                try:
                    del shown[:vsock_sock.send(shown[:65536], socket.MSG_DONTWAIT)]
                except BlockingIOError:
                    pass
                except OSError:
                    break
            if master in wlist:
                keys.flush(master)
            if master in rlist:
                try:
                    out = os.read(master, 65536)
                except BlockingIOError:
                    continue
                except OSError:
                    out = b""
                if not out:
                    break  # child closed the pty (exited)
                shown += _frame(FRAME_DATA, out)
            if vsock_sock in rlist:
                try:
                    chunk = vsock_sock.recv(65536)
                except OSError:
                    chunk = b""
                if not chunk:
                    break  # host hung up
                buf += chunk
                while len(buf) >= 5:
                    ftype = buf[0]
                    flen = struct.unpack(">I", buf[1:5])[0]
                    if len(buf) < 5 + flen:
                        break
                    payload = buf[5:5 + flen]
                    buf = buf[5 + flen:]
                    if ftype == FRAME_DATA:
                        keys.pending += payload
                    elif ftype == FRAME_RESIZE and flen >= 4:
                        c, r = struct.unpack(">HH", payload[:4])
                        _set_winsize(master, r, c)
                    elif ftype == FRAME_EOF and not req.get("view"):
                        # Never on a view: closing the window would end the
                        # shell of the tab it was showing.
                        keys.eof = True
                keys.flush(master)
    finally:
        # Closing the master hangs up the pty, which is what ends the shell in
        # both flavors. For the sandboxed one that also closes agentd's end of
        # the control connection, and the supervisor reaps and kills its child
        # on seeing that -- so there is no pid here to signal, and none to leak.
        try:
            os.close(master)
        except OSError:
            pass
        code = 0
        if proc is not None:
            code = proc.wait(timeout=10.0)
            if code is None:
                code = -1
        else:
            try:
                os.kill(pid, signal.SIGHUP)
            except OSError:
                pass
            try:
                _, status = os.waitpid(pid, 0)
                if hasattr(os, "waitstatus_to_exitcode"):
                    code = os.waitstatus_to_exitcode(status)
                elif os.WIFEXITED(status):
                    code = os.WEXITSTATUS(status)
                else:
                    code = -1
            except OSError:
                pass
        try:
            vsock_sock.sendall(bytes(shown) + _frame(FRAME_EXIT, struct.pack(">i", code)))
        except OSError:
            pass


def _version_mismatch(req):
    """True if the request pins an agentVersion that isn't ours."""
    v = req.get("agentVersion")
    return bool(v) and SELF_HASH is not None and v != SELF_HASH


# Native file ops on the shell channel — the host file browser's data
# plane. JSON in/out on the same length-prefixed framing as exec, but no
# shell: payloads ride base64 inside the JSON, so they aren't subject to
# the kernel's 128 KB per-argv-string cap that a `printf '%s' <b64>`
# round-trip would hit. Chunk caps: requests ≤ 10 MB (MAX_REQUEST_SIZE),
# reads ≤ FILE_READ_MAX per call (host re-calls with offset).
FILE_READ_MAX = 8 * 1024 * 1024


def _file_op(spec):
    """Execute one {"file": {...}} request. Runs as ubuntu — the same
    authority a shell request has, minus the shell."""
    op = spec.get("op", "")
    path = spec.get("path", "")
    try:
        if not path.startswith("/"):
            return {"error": "path must be absolute", "exit_code": 1}
        if op == "list":
            entries = []
            truncated = False
            with os.scandir(path) as it:
                for e in it:
                    if len(entries) >= FILE_LIST_MAX:
                        truncated = True
                        break
                    try:
                        st = e.stat(follow_symlinks=False)
                        isdir = e.is_dir(follow_symlinks=True)
                    except OSError:
                        continue
                    entries.append({
                        "name": e.name,
                        "dir": bool(isdir),
                        "link": e.is_symlink(),
                        "size": int(st.st_size),
                        "mtime": int(st.st_mtime),
                    })
            reply = {"entries": entries, "exit_code": 0}
            if truncated:
                reply["truncated"] = True
            return reply
        if op == "read":
            offset = int(spec.get("offset", 0) or 0)
            length = int(spec.get("length", FILE_READ_MAX) or FILE_READ_MAX)
            length = max(0, min(length, FILE_READ_MAX))
            size = os.path.getsize(path)
            with open(path, "rb") as f:
                f.seek(offset)
                data = f.read(length)
            return {"data": base64.b64encode(data).decode("ascii"),
                    "size": size,
                    "eof": offset + len(data) >= size,
                    "exit_code": 0}
        if op == "write":
            data = base64.b64decode(spec.get("data", "") or "")
            if spec.get("staged") and not spec.get("append"):
                # An upload's staging file (a temp file `rename` later puts
                # in place, a folder's archive): only its owner may read it
                # while it fills (CWE-200) -- the file it replaces may be
                # private. `rename` gives it its final mode. Never through a
                # link planted at its name.
                fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC
                             | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
                with os.fdopen(fd, "wb") as f:
                    os.fchmod(f.fileno(), 0o600)
                    f.write(data)
                return {"exit_code": 0, "size": len(data)}
            # Opened without truncating, then truncated through the same
            # descriptor: an open(O_TRUNC) already strips set-id bits, before
            # they could be read for `_restore_setid`.
            append = bool(spec.get("append"))
            if append and spec.get("offset") is not None:
                # A piece of an upload, with its place in the file: written
                # there, so a piece sent again (its answer was lost) lands on
                # itself instead of being appended twice. The file is never
                # created here: a piece arriving after the copy was given up
                # must not bring it back. `size` in the answer is how a client
                # knows it may send a piece again.
                offset = int(spec["offset"])
                fd = os.open(path, os.O_WRONLY | os.O_CLOEXEC)
                with os.fdopen(fd, "wb") as f:
                    kept = _setid_snapshot(fd)
                    if offset < 0 or os.fstat(fd).st_size < offset:
                        return {"error": "a piece of the file is missing before byte %d" % offset,
                                "exit_code": 1}
                    f.seek(offset)
                    f.write(data)
                    f.flush()
                    _restore_setid(fd, kept, path)
                return {"exit_code": 0, "size": offset + len(data)}
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_CLOEXEC
                         | (os.O_APPEND if append else 0), 0o666)
            with os.fdopen(fd, "wb") as f:
                kept = _setid_snapshot(fd)
                if not append:
                    os.ftruncate(fd, 0)
                f.write(data)
                f.flush()
                _restore_setid(fd, kept, path)
            return {"exit_code": 0} if append else {"exit_code": 0, "size": len(data)}
        if op == "space":
            # The room left where `path` (a folder) is, for this user.
            st = os.statvfs(path)
            return {"free": st.f_bavail * st.f_frsize, "exit_code": 0}
        if op == "mkdir":
            os.makedirs(path, exist_ok=True)
            return {"exit_code": 0}
        if op == "untar":
            # A folder dropped on the file browser, as one archive (the
            # host tars it): unpack into `path`, then drop the archive.
            archive = spec.get("archive", "")
            if not archive.startswith("/"):
                return {"error": "archive must be absolute", "exit_code": 1}
            try:
                return _untar_confined(archive, path)
            finally:
                try:
                    os.unlink(archive)
                except OSError:
                    pass
        if op == "rename":
            # An upload's last step: a complete temp file replaces `dest` in
            # one atomic step, so a copy that fails part-way never leaves the
            # destination truncated. An existing file keeps its owner,
            # permissions, ACLs and extended attributes (_replace_staged); a
            # symlinked destination is written through (like a plain write).
            dest = spec.get("dest", "")
            if not dest.startswith("/"):
                return {"error": "dest must be absolute", "exit_code": 1}
            if os.path.islink(dest):
                dest = os.path.realpath(dest)
            if os.path.isdir(dest):
                return {"error": "%s is a folder" % dest, "exit_code": 1}
            _replace_staged(path, dest)
            return {"exit_code": 0}
        if op == "remove":
            if os.path.isdir(path) and not os.path.islink(path):
                shutil.rmtree(path)
            else:
                os.unlink(path)
            return {"exit_code": 0}
        return {"error": "unknown file op %r" % op, "exit_code": 1}
    except Exception as e:
        return {"error": str(e), "exit_code": 1}


def _current_umask():
    """This process's umask, read without changing it (os.umask would, for
    a moment, under the agent's other threads). Linux: /proc/self/status."""
    try:
        with open("/proc/self/status") as f:
            for line in f:
                if line.startswith("Umask:"):
                    return int(line.split()[1], 8)
    except (OSError, ValueError, IndexError):
        pass
    # Unknown: owner-only, never wider than the user asked for (CWE-732).
    return 0o077


def _new_file_mode(folder):
    """The mode a plain write would give a new file in `folder`: a probe
    file created there the normal way (0666, the umask, and a default ACL
    of the folder's, which the umask alone misses), then removed. Unknown
    (no file can be made there): from the umask."""
    probe = os.path.join(folder, ".bromure-%s.mode" % os.urandom(8).hex())
    try:
        fd = os.open(probe, os.O_WRONLY | os.O_CREAT | os.O_EXCL
                     | os.O_NOFOLLOW | os.O_CLOEXEC, 0o666)
    except OSError:
        return 0o666 & ~_current_umask()
    try:
        return os.fstat(fd).st_mode & 0o777
    finally:
        os.close(fd)
        try:
            os.unlink(probe)
        except OSError:
            pass


def _replace_staged(staged, dest, across=True):
    """Put the complete file `staged` (beside `dest`, same filesystem) in
    place of `dest`. A new destination is a rename. An existing one is too,
    once the staged file carries everything the file had besides its bytes:
    owner and group, mode, and every extended attribute (POSIX ACLs are
    extended attributes here: system.posix_acl_*). Where that can't be
    reproduced (an owner this user can't give, an attribute it can't set),
    the rename is refused, or the file has other hard links, a rename would
    change it or can't, so its own inode
    gets the new bytes instead: its metadata and its links stay as they are,
    the upload no longer atomic there (the staged copy is complete and local,
    so only a full disk can stop it part-way). HostExec's twin:
    StagedReplace.replace."""
    try:
        st = os.stat(dest)
    except FileNotFoundError:
        # The staged file is owner-only while it fills (`write`'s
        # `staged`): a new file gets what a plain write would have given.
        try:
            os.chmod(staged, _new_file_mode(os.path.dirname(dest)))
        except OSError:
            pass
        try:
            os.replace(staged, dest)
        except OSError as e:
            # A dangling symlink into another filesystem (EXDEV): staged
            # again over there, then renamed. A busy target: written
            # through, as a plain write did.
            if e.errno not in (errno.EXDEV, errno.EBUSY):
                raise
            if e.errno != errno.EXDEV or not across or not _replace_across(staged, dest):
                _write_in_place(staged, dest, create=True)
        return
    if st.st_nlink > 1 or not _copy_file_metadata(dest, staged, st):
        _write_in_place(staged, dest)
        return
    try:
        os.replace(staged, dest)
    except OSError as e:
        # Refused (the folder or an ACL forbids removing the file): the
        # file's own permissions may still allow writing it, as a plain
        # write did. So too a symlink's target on another filesystem
        # (EXDEV) or a file mounted on its own (EBUSY), which can't be
        # renamed onto from beside the link. Not atomic there, but the
        # staged copy is complete and local.
        if not isinstance(e, PermissionError) and e.errno not in (errno.EXDEV, errno.EBUSY):
            raise
        # Across filesystems: staged again on the target's own one, so it
        # still lands in one step (CWE-459).
        if e.errno == errno.EXDEV and across and _replace_across(staged, dest):
            return
        _write_in_place(staged, dest)


def _copy_file_metadata(src, dst, st):
    """Give `dst` the owner, group, mode and extended attributes `src` (whose
    stat is `st`) has. False when any of it can't be set."""
    try:
        cur = os.stat(dst)
        if (cur.st_uid, cur.st_gid) != (st.st_uid, st.st_gid):
            os.chown(dst, st.st_uid, st.st_gid)
        # After the chown, which clears set-id bits.
        os.chmod(dst, st.st_mode & 0o7777)
        if hasattr(os, "listxattr"):
            names = os.listxattr(src)
            for name in os.listxattr(dst):
                if name not in names:
                    os.removexattr(dst, name)
            for name in names:
                os.setxattr(dst, name, os.getxattr(src, name))
        return True
    except OSError:
        return False


def _replace_across(staged, dest):
    """`dest` is on another filesystem than `staged` (a symlink's target):
    copy `staged` to a fresh file beside `dest`, on its filesystem, and
    replace `dest` from there (`_replace_staged`) -- in one step, as on the
    same filesystem. A copy that fails (a full disk, a read error) leaves
    `dest` untouched (CWE-459). False when no file can be made there (the
    folder isn't writable): the caller writes in place, with a backup."""
    folder = os.path.dirname(dest)
    tmp = os.path.join(folder, ".bromure-%s.part" % uuid.uuid4().hex)
    try:
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL
                     | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    except OSError:
        return False
    try:
        # Readable again: it may carry `dest`'s write-only mode by now.
        os.chmod(staged, 0o600)
        with os.fdopen(fd, "wb") as out, open(staged, "rb") as src:
            shutil.copyfileobj(src, out, 1 << 20)
            # A write the filesystem deferred (full, remote) fails here or
            # at the close: the copy failed, `dest` stays (CWE-459).
            out.flush()
            os.fsync(out.fileno())
        # Same filesystem now; never across again.
        _replace_staged(tmp, dest, across=False)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    os.unlink(staged)
    return True


def _write_in_place(staged, dest, create=False, nofollow=False):
    """Write `staged`'s bytes into `dest` itself (its inode, links and
    metadata stay). It needs only what a plain upload needs, write access to
    `dest` (CWE-732): the staged file -- this user's own, which
    `_copy_file_metadata` may have given `dest`'s mode, a write-only 0200
    say -- is made readable first, and `dest` is opened write-only. And it
    is never destructive (CWE-459): a new file is filled under a name of its
    own and only then renamed into place (`_create_new`), an existing one
    gets its old bytes back from a copy taken
    first (owner-only, beside `staged`; kept and named in the error if even
    that fails). A `dest` this user may not read can't be copied aside: it
    is written as a plain upload would, without.

    `nofollow`: `dest` is a file that appeared while this upload created it
    (`_create_new`), not one the user named: only a regular file there
    itself is written -- never through a symlink planted there meanwhile,
    which would carry the upload to a file outside its path (CWE-59)."""
    os.chmod(staged, 0o600)
    if create and not os.path.exists(dest):
        _create_new(staged, dest)
        return
    with open(staged, "rb") as src:
        with os.fdopen(_open_for_write(dest, nofollow), "wb") as out:
            # Set-id bits and file capabilities a write strips: read now,
            # put back after (CWE-732).
            kept = _setid_snapshot(out.fileno())
            backup = _copy_aside(dest, staged, same_as=out.fileno() if nofollow else None)
            try:
                shutil.copyfileobj(src, out, 1 << 20)
                out.truncate()
                out.flush()
                # Deferred write errors surface here, while the backup can
                # still put the old bytes back -- not at the close, after.
                os.fsync(out.fileno())
            except BaseException as e:
                if backup is None:
                    raise
                try:
                    out.seek(0)
                    with open(backup, "rb") as old:
                        shutil.copyfileobj(old, out, 1 << 20)
                    out.truncate()
                    out.flush()
                    try:
                        _restore_setid(out.fileno(), kept, dest)
                    except OSError:
                        pass   # the write's own error is the one to report
                except OSError as again:
                    raise OSError(getattr(e, "errno", None) or errno.EIO,
                                  "%s: the write failed (%s) and its old contents couldn't be "
                                  "put back (%s); they are saved in %s"
                                  % (dest, e, again, backup))
                os.unlink(backup)
                raise
            if backup is not None:
                os.unlink(backup)
            _restore_setid(out.fileno(), kept, dest)
    os.unlink(staged)


def _open_for_write(dest, nofollow):
    """`dest` opened write-only. `nofollow`: only a regular file at that
    name itself -- not a symlink (not followed), a FIFO or a device (no
    wait for a reader: non-blocking)."""
    if not nofollow:
        return os.open(dest, os.O_WRONLY | os.O_CLOEXEC)
    try:
        fd = os.open(dest, os.O_WRONLY | os.O_CLOEXEC | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError as e:
        if e.errno not in (errno.ELOOP, errno.ENXIO, errno.EMLINK):
            raise
        fd = None
    if fd is not None:
        try:
            if _is_regular(fd):
                return fd
        except BaseException:
            os.close(fd)
            raise
        os.close(fd)
    raise OSError(errno.EEXIST, "%s: something other than a file appeared there during the "
                  "upload (a symlink?); not written through" % dest)


def _is_regular(fd):
    return (os.fstat(fd).st_mode & 0o170000) == 0o100000


def _create_new(staged, dest):
    """`dest` doesn't exist (or is a dangling symlink, into another
    filesystem maybe): `staged`'s bytes go into a file of this upload's own,
    beside where `dest` leads, and that is renamed into place once complete.
    A copy that fails removes only that file -- never the name `dest`, where
    another writer may have put a finished file of its own meanwhile, which
    a check of the name followed by its removal couldn't rule out (CWE-362).
    The mode a plain write would give it (`_new_file_mode`). And it lands
    only where nothing is yet (`_rename_noreplace`): a file another writer
    put there while this one copied is kept, and written in place as the
    existing file it now is -- its inode, metadata and links stay, with the
    usual backup -- as the exclusive create this replaced did (CWE-362).
    That file is the one at `target`, the name the rename was refused at,
    written only if it is a regular file there: a symlink planted there
    meanwhile is not followed (CWE-59) -- the upload fails instead."""
    target = os.path.realpath(dest)
    folder = os.path.dirname(target)
    tmp = os.path.join(folder, ".bromure-%s.part" % uuid.uuid4().hex)
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL
                 | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    try:
        with os.fdopen(fd, "wb") as out, open(staged, "rb") as src:
            shutil.copyfileobj(src, out, 1 << 20)
            # A write the filesystem deferred fails here or at the close.
            out.flush()
            os.fsync(out.fileno())
        os.chmod(tmp, _new_file_mode(folder))
        _rename_noreplace(tmp, target)
    except FileExistsError:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        _write_in_place(staged, target, nofollow=True)
        return
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    os.unlink(staged)


def _rename_noreplace(src, dst):
    """Rename `src` to `dst` only if nothing is at `dst`, in one step:
    FileExistsError otherwise, `src` left where it is. renameat2's
    RENAME_NOREPLACE; where the filesystem or the C library lacks it, a hard
    link (which never replaces either) and the removal of `src`."""
    try:
        import ctypes
        renameat2 = ctypes.CDLL(None, use_errno=True).renameat2
    except (ImportError, OSError, AttributeError):
        renameat2 = None
    if renameat2 is not None:
        AT_FDCWD, RENAME_NOREPLACE = -100, 1
        if renameat2(AT_FDCWD, os.fsencode(src), AT_FDCWD, os.fsencode(dst), RENAME_NOREPLACE) == 0:
            return
        e = ctypes.get_errno()
        if e not in (errno.ENOSYS, errno.EINVAL, errno.ENOTSUP, errno.EOPNOTSUPP):
            raise OSError(e, os.strerror(e), dst)
    os.link(src, dst)
    os.unlink(src)


def _copy_aside(dest, staged, same_as=None):
    """A copy of `dest`'s bytes in an owner-only file beside `staged`, to put
    back if writing it fails; its path. None when `dest` may not be read
    (write-only): nothing to copy, as a plain upload had none. Any other
    failure raises before `dest` is touched.

    `same_as`: the descriptor `dest` is being written through; the copy is
    taken only from that same file, `dest` opened without following a
    symlink (`_write_in_place`'s `nofollow`)."""
    try:
        if same_as is None:
            src = open(dest, "rb")
        else:
            src = os.fdopen(os.open(dest, os.O_RDONLY | os.O_CLOEXEC | os.O_NOFOLLOW
                                    | os.O_NONBLOCK), "rb")
    except PermissionError:
        return None
    if same_as is not None:
        a, b = os.fstat(src.fileno()), os.fstat(same_as)
        if (a.st_dev, a.st_ino) != (b.st_dev, b.st_ino):
            src.close()
            raise OSError(errno.EEXIST, "%s changed during the upload; not written" % dest)
    backup = os.path.join(os.path.dirname(staged), ".bromure-%s.old" % uuid.uuid4().hex)
    with src:
        fd = os.open(backup, os.O_WRONLY | os.O_CREAT | os.O_EXCL
                     | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
        try:
            with os.fdopen(fd, "wb") as old:
                shutil.copyfileobj(src, old, 1 << 20)
                # A backup cut short would put the wrong bytes back.
                old.flush()
                os.fsync(old.fileno())
        except BaseException:
            os.unlink(backup)
            raise
    return backup


def _setid_snapshot(fd):
    """What writing the open file `fd` may make the kernel strip, read
    before the write: its set-user-ID / set-group-ID bits (cleared when a
    user without CAP_FSETID writes it, on Linux and macOS alike) and its
    file capabilities (security.capability, removed on any write). None
    when it has neither -- nothing to put back."""
    mode = os.fstat(fd).st_mode & 0o7777
    caps = None
    if hasattr(os, "getxattr"):
        try:
            caps = os.getxattr(fd, "security.capability")
        except OSError:
            caps = None
    if not mode & 0o6000 and caps is None:
        return None
    return (mode, caps)


def _restore_setid(fd, kept, path):
    """Put back what the write stripped (`_setid_snapshot`), through the
    same descriptor. Raises when it can't (file capabilities need
    CAP_SETFCAP; a set-group-ID bit, membership of the group): the bytes
    are in, but the file is no longer what it was, so the upload must not
    report a plain success (CWE-732)."""
    if kept is None:
        return
    mode, caps = kept
    if os.fstat(fd).st_mode & 0o7777 != mode:
        try:
            os.fchmod(fd, mode)
        except OSError:
            pass
    mode_lost = os.fstat(fd).st_mode & 0o7777 != mode
    if caps is not None:
        try:
            now = os.getxattr(fd, "security.capability")
        except OSError:
            now = None
        if now != caps:
            try:
                os.setxattr(fd, "security.capability", caps)
            except OSError as e:
                raise OSError(e.errno, "%s was written, but its file capabilities "
                              "were cleared and could not be restored: %s" % (path, e.strerror))
    if mode_lost:
        raise OSError(errno.EPERM, "%s was written, but its set-user-ID/set-group-ID "
                      "permissions were cleared and could not be restored" % path)


def _untar_confined(archive, dest):
    """Extract `archive` under `dest` and nowhere else. Each entry is checked
    before it's written: no absolute names, no `..`, nothing that resolves
    outside `dest` (through a link already there or one unpacked earlier
    from the same archive), links only to targets inside `dest`, and only
    files, folders and links — no devices or FIFOs. An entry that fails is
    skipped and reported; the rest land. Python's "data" filter (3.12+)
    runs on top: it also strips set-uid bits and the archive's ownership."""
    os.makedirs(dest, exist_ok=True)
    root = os.path.realpath(dest)

    def inside(p):
        return p == root or p.startswith(root + os.sep)

    skipped = []
    extracted = 0
    with tarfile.open(archive, "r:*") as tf:
        for m in tf:
            name = m.name
            parts = name.replace("\\", "/").split("/")
            unsafe = (name.startswith("/") or ".." in parts
                      or not (m.isreg() or m.isdir() or m.issym() or m.islnk()))
            if not unsafe:
                unsafe = not inside(os.path.realpath(os.path.join(root, name)))
            if not unsafe and (m.issym() or m.islnk()):
                link = m.linkname
                base = os.path.dirname(os.path.join(root, name)) if m.issym() else root
                unsafe = (link.startswith("/")
                          or not inside(os.path.realpath(os.path.join(base, link))))
            if unsafe:
                skipped.append(name)
                continue
            m.mode &= 0o777   # no set-uid/set-gid/sticky, whatever the Python
            try:
                if hasattr(tarfile, "data_filter"):
                    tf.extract(m, root, filter="data")
                else:
                    tf.extract(m, root)
                extracted += 1
            except (tarfile.TarError, OSError):
                skipped.append(name)
    return {"exit_code": 0, "extracted": extracted,
            "skipped": skipped[:20], "skippedCount": len(skipped)}


# Commands and file ops whose connection was replaced while they still run.
# Replaced only once they ended, four slow ones (a git status in a big
# repository) held the whole pool, and everything else the host asked of the
# workspace timed out ("the shell agent didn't answer"). Past this many, the
# next ones are replaced as they end, so a host that keeps asking can't pile
# up processes without end.
COMMANDS_REPLACED_AT_ONCE = 16
_COMMANDS_RUNNING = threading.BoundedSemaphore(COMMANDS_REPLACED_AT_ONCE)


def _shell_handle_connection(vsock_sock, replenish_fn):
    """Wait for a command from the host, execute it, return the result."""
    replenished = False
    counted = False
    version_exit = False
    try:
        hdr = _recv_exact(vsock_sock, 4)
        if not hdr:
            return  # finally: close + replenish (once — see finally)

        length = struct.unpack(">I", hdr)[0]
        if length > MAX_REQUEST_SIZE:
            return  # finally: close + replenish (once — see finally)

        data = _recv_exact(vsock_sock, length)
        if not data:
            return  # finally: close + replenish (once — see finally)

        req = json.loads(data.decode("utf-8"))
        cmd = req.get("cmd", "")
        timeout = req.get("timeout", 30)
        workdir = req.get("workdir")
        version_exit = _version_mismatch(req)

        # A system package the user approved (Sandbox drawer): the root
        # supervisor installs it. agentd only relays; it has no root under the
        # strict sandbox, and the sandboxed agent can't reach the supervisor.
        apt = req.get("apt_install")
        if isinstance(apt, dict):
            # Longer than the supervisor's own deadline for the whole install
            # (APT_DEADLINE_S plus its stop grace), so "no reply" never means
            # "apt is still running": the supervisor always answers first.
            reply = _sandbox_ctl_request({"op": "apt_install",
                                          "packages": apt.get("packages") or []},
                                         timeout=APT_REPLY_WAIT_S)
            if reply is None:
                resp = {"exit_code": 1, "output": "no reply from the sandbox supervisor"}
            else:
                resp = {"exit_code": int(reply.get("exit_code", 1)),
                        "output": reply.get("output") or reply.get("reason") or ""}
            resp_data = _shell_reply_bytes(resp, lambda: {
                "exit_code": 1, "output": "the install's output is too large to return"})
            vsock_sock.sendall(struct.pack(">I", len(resp_data)) + resp_data)
            return  # finally: close + replenish
        # The host's firewall cut a proxied connection: reset its bridge.
        abort = req.get("bridge_abort")
        if isinstance(abort, dict):
            try:
                if "client_sport" in abort:
                    resp = _bridge_abort((str(abort.get("client_peer", "")),
                                          int(abort.get("client_sport", -1))), by_client=True)
                else:
                    resp = _bridge_abort(int(abort.get("port", -1)))
            except (TypeError, ValueError):
                resp = {"error": "bad port", "exit_code": 1}
            resp_data = json.dumps(resp).encode("utf-8")
            vsock_sock.sendall(struct.pack(">I", len(resp_data)) + resp_data)
            return  # finally: close + replenish
        # Anything that touches the workspace waits for the sandbox; see
        # sandbox_gate(). A file op, an exec and an interactive session all do.
        # Nothing here falls back to running unconfined.
        if req.get("file") or req.get("interactive") or cmd:
            if not _SANDBOX_READY.is_set() and not replenished:
                # We are about to hold this connection for as long as the sandbox
                # takes. The pool is small, so several execs at boot would drain
                # it and starve roster and status traffic -- which is the channel
                # the host uses to find out why the workspace is slow. Refill
                # first, then block.
                replenished = True
                replenish_fn()
            elif (not req.get("interactive")
                    and _COMMANDS_RUNNING.acquire(blocking=False)):
                counted = replenished = True
                replenish_fn()
            ready, why = sandbox_gate(through_sentry_hold=bool(req.get("interactive")))
            if not ready:
                log("shell", "refusing a workspace request: %s" % why)
                resp_data = json.dumps({
                    "stdout": "", "stderr": "sandbox unavailable: %s" % why,
                    "exit_code": 75,
                }).encode("utf-8")
                vsock_sock.sendall(struct.pack(">I", len(resp_data)) + resp_data)
                return

        # Native file op (host file browser) — no shell involved.
        fileop = req.get("file")
        if isinstance(fileop, dict):
            resp_data = _shell_reply_bytes(_file_op(fileop), lambda: {
                "error": "the reply is too large to return", "exit_code": 1})
            vsock_sock.sendall(struct.pack(">I", len(resp_data)) + resp_data)
            return  # finally: close + replenish (+ version-pinned respawn)

        # Interactive PTY session (`exec -it`, a tab attach running
        # `tmux attach`, or a host terminal view): allocate a pty, run the
        # command on it, and stream raw bytes framed over the vsock until the
        # child exits.
        if req.get("interactive"):
            # Replenish on claim, not on close: this connection is now held for
            # the life of the terminal session (possibly hours). Without an
            # immediate replacement, N concurrent host terminals would drain the
            # POOL_SIZE idle connections and starve exec/roster traffic.
            # Once only: a request that waited for the sandbox was replaced
            # already, and each replenish is one more pool slot.
            if not replenished:
                replenished = True
                replenish_fn()
            _run_interactive(vsock_sock, req)
            return  # finally below closes the vsock

        # Source $META/proxy.env before running so the command sees
        # HTTPS_PROXY + the per-language CA bundle paths. .bashrc only sources
        # proxy.env for interactive shells (the `case $- in *i*) return` guard);
        # the shell subprocess.run() spawns below is non-interactive, so without
        # this prefix curl / pip / npm bypass the MITM proxy entirely.
        # `META`, not a hardcoded /mnt/bromure-meta. Everywhere else in this file
        # the meta share is `META`; these preludes were the exception, and the
        # exception mattered: under Landlock the ruleset grants the share at the
        # path the supervisor was told about, so a prelude naming a different path
        # is denied on `open` -- while `[ -r ]` still says yes, because Landlock
        # (ABI 4) hooks file_open and not access(2). The result is every host exec
        # failing inside the guard that was supposed to make it safe. Found by the
        # first test that drove `vm exec` over vsock instead of calling _ws_run
        # directly.
        env_prefix = (
            "if [ -r %(meta)s/proxy.env ]; then "
            "set -a; . %(meta)s/proxy.env; set +a; "
            "fi; " % {"meta": META}
        )
        argv = req.get("argv")
        if isinstance(argv, list) and len(argv) > 1:
            # kubectl-style argument vector (`vm exec ws -- bash -c '…'`):
            # execute it verbatim — the host used to join argv with spaces
            # and re-parse through this shell, which silently dropped the
            # caller's quoting (bash -c 'a; b' ran as `bash -c a` + `b`).
            # proxy.env still applies via an sh trampoline that execs "$@".
            runnable = ["/bin/sh", "-c", env_prefix + 'exec "$@"', "sh"] + [
                str(a) for a in argv
            ]
            use_shell = False
        else:
            # A single token — or a legacy host that only sends "cmd" —
            # keeps full shell semantics, so `vm exec ws -- 'ls | head'`
            # stays a pipeline.
            if isinstance(argv, list) and argv:
                cmd = str(argv[0])
            runnable = env_prefix + cmd
            use_shell = True

        try:
            # errors="replace": byte-capped output (tail -c / head -c of a
            # transcript) can cut mid UTF-8 sequence; a strict decode threw
            # here and collapsed the WHOLE exec to exit -1, freezing every
            # host feature riding this channel for that poll.
            # The host's non-interactive exec runs a command IN A WORKDIR, so
            # it is workspace content by definition and must be confined when a
            # sandbox is applied -- otherwise `vm exec` is a way to run anything
            # the agent can write to, outside the ruleset.
            result = _ws_run(
                (["/bin/sh", "-c", runnable] if use_shell else runnable),
                capture_output=True, text=True, timeout=timeout, cwd=workdir
            )
            if getattr(result, "truncated", False):
                # Cut output is not the command's output: a transcript read
                # would pass for whole and its offsets for exact. An error,
                # not part of it.
                response = {
                    "stdout": "",
                    "stderr": "bromure: the command printed more than %d MiB "
                              "(stdout and stderr together); its output is not "
                              "returned\n" % (CAPTURE_LIMIT >> 20),
                    "exit_code": -1,
                    "truncated": True,
                }
            else:
                response = {
                    "stdout": result.stdout,
                    "stderr": result.stderr,
                    "exit_code": result.returncode,
                }
            # Additive, and only when there is something to say. This is the one
            # channel that still works when the ATTESTOR is down -- and attestd
            # is what sends `sandbox_status`, so a workspace with no attestor
            # cannot report its own most important problem through the usual
            # route. A host that ignores the key reads exactly the reply it read
            # before.
            notes = guest_warnings()
            if notes:
                response["warnings"] = notes
        except subprocess.TimeoutExpired:
            response = {
                "stdout": "",
                "stderr": f"Command timed out after {timeout}s",
                "exit_code": -1,
            }
        except Exception as e:
            response = {
                "stdout": "",
                "stderr": str(e),
                "exit_code": -1,
            }

        resp_data = _exec_response_bytes(response)
        resp_hdr = struct.pack(">I", len(resp_data))
        vsock_sock.sendall(resp_hdr + resp_data)

    except (BrokenPipeError, ConnectionResetError, OSError) as e:
        log("shell", "connection error: %s" % e)
    finally:
        try:
            vsock_sock.close()
        except OSError:
            pass
        if counted:
            _COMMANDS_RUNNING.release()
        if not replenished:
            replenish_fn()
        if version_exit:
            # Host pinned a newer agentVersion: request is done, so hand off to
            # a fresh process (systemd Restart=always respawns from the staged
            # source, which the host has already updated).
            log("shell", "agentVersion mismatch — exiting after request")
            os._exit(0)


def _shell_connect_to_host():
    """Open a vsock connection to the host. Returns socket or None."""
    try:
        s = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
        s.connect((HOST_CID, SHELL_VSOCK_PORT))
        return s
    except (ConnectionRefusedError, ConnectionResetError, OSError):
        return None


# The host's idle connections are a pool of POOL_SIZE: each one a request
# claims (an exec, a terminal, a file op) is replaced (`replenish`). A
# replacement used to be tried 20 times, 0.1 s apart, then given up for
# good -- and nothing tried again. A burst of runs starting at once (several
# commit reviews) drained the pool while the host was slow to accept, the
# replacements gave up, and the workspace could never open a shell or a
# session again until agentd restarted ("No shell connection"). So each
# missing slot has a filler that keeps trying, backing off, for as long as
# agentd runs. The fillers connect side by side -- one per missing slot,
# never more: the host waits ~3 s for a pooled connection, and replacements
# taking turns behind a slow connect() didn't all arrive in time.
SHELL_REFILL_BACKOFF_MIN = 0.1
SHELL_REFILL_BACKOFF_MAX = 5.0


class _ShellPool:
    """POOL_SIZE idle connections to the host, kept topped up. `replenish()`
    says one was used (or lost): a filler opens its replacement, retrying with
    backoff until it gets one -- never giving up while `running()`."""

    def __init__(self, connect, handle, running, sleep=time.sleep,
                 clock=time.monotonic, size=None):
        self._connect, self._handle, self._running = connect, handle, running
        self._sleep, self._clock = sleep, clock
        self._size = POOL_SIZE if size is None else size
        self._lock = threading.Lock()
        self._missing = 0          # fillers at work: one per missing slot
        self._initial = 0          # of the first fill, still to come
        self._outage = None        # (since, failed attempts) while the host refuses
        self.established = 0       # connections opened, ever (tests, logs)

    def replenish(self):
        with self._lock:
            self._missing += 1
        threading.Thread(target=self._fill_one, daemon=True).start()

    def missing(self):
        with self._lock:
            return self._missing

    def _fill_one(self):
        backoff = SHELL_REFILL_BACKOFF_MIN
        while self._running():
            try:
                s = self._connect()
            except Exception as e:  # never lose the slot: a failure like any other
                log("shell", "pool connect failed: %s" % e)
                s = None
            if s is None:
                with self._lock:
                    first = self._outage is None
                    since, failed = self._outage or (self._clock(), 0)
                    self._outage = (since, failed + 1)
                    missing = self._missing
                if first:
                    log("shell", "the host isn't taking pool connections; retrying"
                                 " until it does (%d missing)" % missing)
                self._sleep(backoff)
                backoff = min(backoff * 2, SHELL_REFILL_BACKOFF_MAX)
                continue
            with self._lock:
                self._missing -= 1
                self.established += 1
                outage = self._outage
                if outage is not None and self._missing == 0:
                    self._outage = None
                else:
                    outage = None
                ready = False
                if self._initial > 0:
                    self._initial -= 1
                    ready = self._initial == 0
            threading.Thread(target=self._handle, args=(s, self.replenish),
                             daemon=True).start()
            if outage is not None:
                failed = outage[1]
                log("shell", "pool connection to the host restored after %d failed"
                             " attempt%s (%.1f s)" % (failed, "" if failed == 1 else "s",
                                                     self._clock() - outage[0]))
            if ready:
                log("shell", "pool ready (%d connections)" % self._size)
            return
        with self._lock:
            self._missing -= 1

    def run(self):
        """Fills the pool, then keeps it full (the fillers). Returns when
        agentd stops."""
        with self._lock:
            self._initial = self._size
        for _ in range(self._size):
            self.replenish()
        while self._running():
            time.sleep(0.2)


def shell_agent_service():
    """Guest-initiated vsock pool to host port 5800 (see shell-agent.py)."""
    log("shell", "starting")
    _ShellPool(_shell_connect_to_host, _shell_handle_connection, _RUNNING.is_set).run()


# ─────────────── §4 vm-bridge (local listeners → host vsock MITM) ───────────
# Bridges several in-VM clients to the host's MITM engine over vsock:
#   • HTTP proxy:  0.0.0.0:65534 (TCP; proxy_port)   →  vsock CID 2 port 8443
#   • ssh-agent:   /tmp/bromure-agent.sock (Unix)    →  vsock CID 2 port 8444
#   • AWS creds:   /tmp/bromure-aws-creds.sock (Unix) →  vsock CID 2 port 8445
#   • Local LLM:   127.0.0.1:11434 (TCP)             →  vsock CID 2 port 8446
# Bytes are pumped both directions per connection. No TLS, no inspection.
BRIDGE_LOG_PATH = "/tmp/bromure-vm-bridge.log"


def _bridge_log(msg):
    try:
        now = time.time()
        stamp = time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(now))
        with open(BRIDGE_LOG_PATH, "a") as f:
            f.write("%s.%03dZ %s\n" % (stamp, int(now * 1000) % 1000, msg))
    except Exception:
        pass


# How long a bridged client waits for the host to accept its vsock connection.
# The kernel's default connect timeout is 2 s, and the host accepts vsock
# connections one after another: a burst of parallel clients (docker push, API
# discovery) queued past 2 s, and each one that did was reset. A slow accept is
# not a dead host, so the bridge waits it out: a timed-out connect is retried
# until the deadline. A refused or reset one (nothing listening on that port, or
# a host restarting its listener) is retried only briefly, so a client of a
# service the host doesn't run hears so at once.
BRIDGE_CONNECT_DEADLINE = 30.0
BRIDGE_CONNECT_ATTEMPT = 15.0
BRIDGE_REFUSED_RETRY_FOR = 2.0
BRIDGE_TIMEOUT_ERRNOS = (errno.ETIMEDOUT, errno.EINTR)
BRIDGE_REFUSED_ERRNOS = (errno.ECONNREFUSED, errno.ECONNRESET)
# A connect slower than this is logged, so host-side accept lag shows up in the
# bridge log before it costs anyone a failure.
BRIDGE_SLOW_CONNECT = 1.0


def _vsock_connect(vsock_port, label, deadline=None, attempt=None,
                   make_socket=None, sleep=time.sleep, clock=time.monotonic):
    """A vsock connection to the host's `vsock_port`, retried until `deadline`
    seconds have passed. Raises the last OSError when it runs out."""
    deadline = BRIDGE_CONNECT_DEADLINE if deadline is None else deadline
    attempt = BRIDGE_CONNECT_ATTEMPT if attempt is None else attempt
    if make_socket is None:
        def make_socket():
            return socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
    started = clock()
    tries = 0
    backoff = 0.05
    while True:
        tries += 1
        left = deadline - (clock() - started)
        host = make_socket()
        try:
            if (not _vsock_set_connect_timeout(host, max(0.1, min(attempt, left)))
                    and not _CONNECT_TIMEOUT_WARNED and hasattr(socket, "AF_VSOCK")
                    and getattr(host, "family", None) == socket.AF_VSOCK):
                _CONNECT_TIMEOUT_WARNED.append(True)
                _bridge_log("[%s] could not set the vsock connect timeout; "
                            "the kernel's 2 s default applies" % label)
            host.connect((HOST_CID, vsock_port))
        except OSError as e:
            host.close()
            elapsed = clock() - started
            if e.errno in BRIDGE_TIMEOUT_ERRNOS:
                left = deadline - elapsed
            elif e.errno in BRIDGE_REFUSED_ERRNOS:
                left = min(deadline, BRIDGE_REFUSED_RETRY_FOR) - elapsed
            else:
                raise
            if left <= backoff:
                raise
            _bridge_log("[%s] vsock connect to host:%d attempt %d failed: %s"
                        "; retrying" % (label, vsock_port, tries, e))
            sleep(backoff)
            backoff = min(backoff * 2, 1.0)
            continue
        took = clock() - started
        if took >= BRIDGE_SLOW_CONNECT or tries > 1:
            _bridge_log("[%s] vsock connect to host:%d took %.2fs (%d attempt%s)"
                        % (label, vsock_port, took, tries,
                           "" if tries == 1 else "s"))
        return host


# SO_VM_SOCKETS_CONNECT_TIMEOUT from <linux/vm_sockets.h>: 6 (the _OLD name,
# which is the only one on 64-bit), taking a native struct timeval. CPython
# neither names it nor can pass it: socket.setsockopt on an AF_VSOCK socket
# takes an int and hands the kernel a u64, which it refuses (EINVAL). So the
# option goes through libc.
_VSOCK_CONNECT_TIMEOUT_OPT = 6
_LIBC = []
_CONNECT_TIMEOUT_WARNED = []


def _vsock_set_connect_timeout(sock, seconds):
    """Set the socket's vsock connect timeout to `seconds`. Best effort: where
    it can't be set the kernel's 2 s default applies, and the retry loop in
    _vsock_connect still waits out a slow host."""
    level = getattr(socket, "AF_VSOCK", None)
    if level is None or getattr(sock, "family", None) != level:
        return False
    try:
        if not _LIBC:
            import ctypes
            _LIBC.append(ctypes.CDLL(None, use_errno=True))
        import ctypes
        sec = int(seconds)
        tv = struct.pack("@ll", sec, int((seconds - sec) * 1000000))
        rc = _LIBC[0].setsockopt(ctypes.c_int(sock.fileno()), ctypes.c_int(level),
                                 ctypes.c_int(_VSOCK_CONNECT_TIMEOUT_OPT),
                                 ctypes.c_char_p(tv), ctypes.c_uint(len(tv)))
        return rc == 0
    except Exception:
        return False


# What a client of an HTTP bridge (the proxy, the local LLM engine) reads when
# the host could not be reached: a proxy error it can show and retry, not a
# reset. curl prints "CONNECT tunnel failed, response 503"; docker and most HTTP
# clients retry a 503 with Retry-After.
BRIDGE_HTTP_LABELS = ("http", "llm")


def _bridge_unavailable_reply(reason):
    body = ("Bromure: the host proxy did not answer (%s). Retry.\n"
            % reason).encode("utf-8", "replace")
    return (b"HTTP/1.1 503 Service Unavailable\r\n"
            b"Content-Type: text/plain; charset=utf-8\r\n"
            b"Retry-After: 1\r\n"
            b"Connection: close\r\n"
            b"Content-Length: " + str(len(body)).encode("ascii") + b"\r\n"
            b"\r\n" + body)


def _bridge_refuse(client, label, reason, drain_for=1.0):
    """End a client the bridge couldn't serve without resetting it.

    Closing a socket with unread bytes in its receive queue sends an RST, and
    the client's request (the CONNECT line, an agent query) is exactly such
    bytes. So: answer HTTP clients with a 503, send FIN, read what the client
    sent until it closes or `drain_for` passes, then close."""
    try:
        if label in BRIDGE_HTTP_LABELS:
            try:
                client.settimeout(drain_for)
                client.sendall(_bridge_unavailable_reply(reason))
            except OSError:
                pass
        try:
            client.shutdown(socket.SHUT_WR)
        except OSError:
            pass
        end = time.monotonic() + drain_for
        while True:
            left = end - time.monotonic()
            if left <= 0:
                break
            try:
                client.settimeout(left)
                if not client.recv(64 * 1024):
                    break
            except OSError:
                break
    finally:
        try:
            client.close()
        except OSError:
            pass


class _BridgeConn(object):
    """One bridged client connection; `aborted` once the host asked to reset
    it (the firewall cut it), so the pumps don't close it gracefully."""

    def __init__(self, client, host):
        self.client = client
        self.host = host
        self.aborted = False


# Open bridges by their guest-side vsock port (what the host sees as the
# connection's source port), so the host can abort one: {"bridge_abort":
# {"port": N}} on the shell channel.
_BRIDGES = {}
# The same bridges by their client's address and source port (the `peer` and
# `sport` the BROMURE-CLIENT preamble names; docker-network clients share the
# bridge, so the port alone isn't unique): a host whose vsock doesn't tell it
# the guest's source port (Firecracker's hybrid vsock, the Linux daemon) names
# the connection by those instead: {"bridge_abort": {"client_sport": N,
# "client_peer": "<ip>"}}.
_BRIDGES_BY_CLIENT = {}
_BRIDGES_LOCK = threading.Lock()


RELAY_CHUNK = 64 * 1024


def _relay(src, dst, on_first=None, moved=None):
    """Copy bytes from src to dst until src ends; the bytes moved (also kept
    in `moved[0]` as they go, for a caller that's told of an error).

    Into one buffer, reused: `recv` makes a new 64 KB object for every read,
    and with a thread per direction of every open connection that churn is
    spread over glibc's per-thread arenas, which keep what's freed. On glibc
    2.39, 150 idle connections: 112 MB resident before, 78 MB after.
    `on_first` sees the first chunk (a copy)."""
    buf = bytearray(RELAY_CHUNK)
    view = memoryview(buf)
    total = 0
    while True:
        n = src.recv_into(buf)
        if not n:
            return total
        if on_first is not None:
            on_first(bytes(view[:n]))
            on_first = None
        dst.sendall(view[:n])
        total += n
        if moved is not None:
            moved[0] = total


def _bridge_pump(src, dst, conn=None, to_client=False):
    """Copy bytes from src to dst until either side closes."""
    try:
        _relay(src, dst)
    except (OSError, ConnectionError):
        pass
    finally:
        # An aborted connection must reach the client as a reset, never as
        # a clean end of stream (a cut download would otherwise drain what
        # is buffered and end like a short, "successful" transfer).
        if not (to_client and conn is not None and conn.aborted):
            try:
                dst.shutdown(socket.SHUT_WR)
            except OSError:
                pass


def _bridge_abort(port, by_client=False):
    """Reset the client side of the bridge whose vsock port is `port` (the
    host's firewall cut that connection): RST, not FIN. `by_client`: `port` is
    the client's (address, source port) instead (the preamble's peer and
    sport)."""
    with _BRIDGES_LOCK:
        conn = (_BRIDGES_BY_CLIENT if by_client else _BRIDGES).get(port)
    if conn is None:
        return {"aborted": False, "exit_code": 0}
    conn.aborted = True
    try:
        conn.client.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER,
                               struct.pack("ii", 1, 0))
    except OSError:
        pass
    # Wake both pumps without sending anything to the client: SHUT_RD on the
    # client (no FIN for TCP), and the host side fully. _bridge then closes
    # the client with linger 0 — a reset.
    for sock, how in ((conn.client, socket.SHUT_RD), (conn.host, socket.SHUT_RDWR)):
        try:
            sock.shutdown(how)
        except OSError:
            pass
    return {"aborted": True, "exit_code": 0}


# One line, written to the HOST end of the HTTP bridge before any client byte.
#
# Why it exists. Every non-OpenShell workspace gets `HTTPS_PROXY=http://
# 127.0.0.1:<proxy_port>`, so `curl`, `npm`, `pip` and git-over-https connect to
# LOOPBACK. The kernel sentry sees that flow and reports it, but its destination
# is the proxy, not the site -- on its own it reads "curl → 127.0.0.1", which is
# true and useless. The client's SOURCE PORT is the one value present on both
# sides: the sentry puts it in the flow's `sport`, and this line hands the same
# number to the MITM, which already knows the CONNECT target and every L7
# decision on that connection. With the two joined, the row becomes
# "curl → CONNECT example.com:443 → GET /path (allowed)".
#
# It has to be the first thing on the wire. `addr` comes from `accept()`, so it
# is known before the client has sent anything, and it is written before the
# pumps start rather than racing them.
#
# Trailing newline and a version number, so a host that has not been taught the
# line can skip it, and a later field can be added without breaking the parse.
# Only on the HTTP bridge -- ssh, aws and llm carry their own protocols from the
# first byte and must not be prefixed.
BRIDGE_PREAMBLE_VERSION = 1


def _client_preamble(addr):
    """`BROMURE-CLIENT 1 sport=<port> peer=<ip>\n`, or None if disabled.

    Docker-bridge peers get one too, with `peer` being the container's address:
    the sentry will have no flow for a process inside a container (it is not a
    guest process), and the host simply gets a peer it cannot join, which is
    better than a join it makes to the wrong process.
    """
    if os.environ.get("BROMURE_BRIDGE_PREAMBLE") == "0":
        return None
    try:
        peer, sport = addr[0], int(addr[1])
    except (TypeError, ValueError, IndexError):
        return None
    return ("BROMURE-CLIENT %d sport=%d peer=%s\n"
            % (BRIDGE_PREAMBLE_VERSION, sport, peer)).encode("ascii",
                                                              "replace")


def _bridge(client, vsock_port, label, preamble=None):
    """Open a vsock connection to the host, then pump both directions."""
    try:
        host = _vsock_connect(vsock_port, label)
    except Exception as e:
        # Any failure, not only OSError: an unrefused client would be closed
        # with its request unread, which is the reset this replaces.
        _bridge_log("[%s] vsock connect to host:%d failed: %s"
                    % (label, vsock_port, e))
        _bridge_refuse(client, label, "connect failed")
        return

    if preamble:
        try:
            host.sendall(preamble)
        except OSError as e:
            # Fail the connection rather than bridging it unannounced. A stream
            # the host reads as HTTP when it expected a preamble is a worse
            # outcome than a refused request the client will retry, and a silent
            # half-written line is the one state nobody can parse.
            _bridge_log("[%s] could not write the client preamble: %s"
                        % (label, e))
            host.close()
            _bridge_refuse(client, label, "preamble not sent")
            return

    conn = _BridgeConn(client, host)
    try:
        local_port = host.getsockname()[1]
    except (OSError, IndexError, TypeError):
        local_port = None
    if local_port is not None:
        with _BRIDGES_LOCK:
            _BRIDGES[local_port] = conn
    client_port = None
    if preamble:
        try:
            peer = client.getpeername()
            client_port = (str(peer[0]), int(peer[1]))
        except (OSError, IndexError, TypeError, ValueError):
            client_port = None
    if client_port is not None:
        with _BRIDGES_LOCK:
            _BRIDGES_BY_CLIENT[client_port] = conn
    _bridge_log("[%s] bridging client → host:%d" % (label, vsock_port))
    t1 = threading.Thread(target=_bridge_pump, args=(client, host, conn, False), daemon=True)
    t2 = threading.Thread(target=_bridge_pump, args=(host, client, conn, True), daemon=True)
    t1.start()
    t2.start()
    t1.join()
    t2.join()
    if local_port is not None:
        with _BRIDGES_LOCK:
            if _BRIDGES.get(local_port) is conn:
                del _BRIDGES[local_port]
    if client_port is not None:
        with _BRIDGES_LOCK:
            if _BRIDGES_BY_CLIENT.get(client_port) is conn:
                del _BRIDGES_BY_CLIENT[client_port]
    client.close()
    host.close()


def _proxy_allowed_nets():
    """Networks permitted to use the HTTP proxy: loopback + docker bridges.

    We bind 0.0.0.0 so containers reach us via the bridge gateway, but only
    *serve* loopback + docker bridge subnets — LAN/NAT peers are refused. Always
    include 127.0.0.0/8 and docker's default pool (172.16.0.0/12), plus any live
    docker0 / br-* interface subnets.
    """
    nets = [
        ipaddress.ip_network("127.0.0.0/8"),
        ipaddress.ip_network("172.16.0.0/12"),
    ]
    try:
        out = subprocess.check_output(
            ["ip", "-o", "-f", "inet", "addr", "show"],
            text=True, stderr=subprocess.DEVNULL, timeout=5)
        for line in out.splitlines():
            parts = line.split()
            if len(parts) >= 4 and (parts[1].startswith("docker")
                                    or parts[1].startswith("br-")):
                try:
                    nets.append(ipaddress.ip_network(parts[3], strict=False))
                except ValueError:
                    pass
    except Exception:
        pass
    return nets


def _proxy_peer_allowed(nets, addr):
    try:
        ip = ipaddress.ip_address(addr)
    except ValueError:
        return False
    return any(ip in n for n in nets)


def bridge_http_proxy_service():
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    # Bind 0.0.0.0 so docker containers can route through the MITM proxy via the
    # bridge gateway. We still firewall in userspace: only loopback + docker
    # bridge peers are served, so the open bind isn't exposed to LAN/NAT.
    s.bind(("0.0.0.0", HTTP_PROXY_TCP_PORT))
    s.listen(64)
    allowed = _proxy_allowed_nets()
    _bridge_log("[http] listening on 0.0.0.0:%d (allowed: %s)"
                % (HTTP_PROXY_TCP_PORT,
                   ", ".join(str(n) for n in allowed)))
    while True:
        conn, addr = s.accept()
        if not _proxy_peer_allowed(allowed, addr[0]):
            # dockerd starts on demand and adds bridges later: look again.
            allowed = _proxy_allowed_nets()
        if not _proxy_peer_allowed(allowed, addr[0]):
            _bridge_log("[http] refused %s (not loopback / docker bridge)"
                        % addr[0])
            try:
                conn.close()
            except OSError:
                pass
            continue
        threading.Thread(
            target=_bridge,
            args=(conn, HTTP_PROXY_VSOCK_PORT, "http", _client_preamble(addr)),
            daemon=True).start()


def bridge_ssh_agent_service():
    try:
        os.unlink(SSH_AGENT_UNIX_PATH)
    except FileNotFoundError:
        pass
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.bind(SSH_AGENT_UNIX_PATH)
    os.chmod(SSH_AGENT_UNIX_PATH, 0o600)
    s.listen(8)
    _bridge_log("[ssh] listening on %s" % SSH_AGENT_UNIX_PATH)
    while True:
        conn, _addr = s.accept()
        threading.Thread(
            target=_bridge, args=(conn, SSH_AGENT_VSOCK_PORT, "ssh"),
            daemon=True).start()


def bridge_aws_creds_service():
    try:
        os.unlink(AWS_CREDS_UNIX_PATH)
    except FileNotFoundError:
        pass
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.bind(AWS_CREDS_UNIX_PATH)
    os.chmod(AWS_CREDS_UNIX_PATH, 0o600)
    s.listen(8)
    _bridge_log("[aws] listening on %s" % AWS_CREDS_UNIX_PATH)
    while True:
        conn, _addr = s.accept()
        threading.Thread(
            target=_bridge, args=(conn, AWS_CREDS_VSOCK_PORT, "aws"),
            daemon=True).start()


def bridge_llm_engine_service():
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("127.0.0.1", LLM_ENGINE_TCP_PORT))
    s.listen(64)
    _bridge_log("[llm] listening on 127.0.0.1:%d" % LLM_ENGINE_TCP_PORT)
    while True:
        conn, _addr = s.accept()
        threading.Thread(
            target=_bridge, args=(conn, LLM_ENGINE_VSOCK_PORT, "llm"),
            daemon=True).start()



# ─────────────── §4b vsock relay (for what the sandbox confines) ────────────
# Under an OpenShell sandbox the workload's seccomp filter refuses AF_VSOCK, as
# OpenShell's own does: with it, a confined process could reach every port the
# host listens on -- the shell pool (5800) whose connections carry the host's
# commands, the attestor (5840), the sentry's stream (5841) -- and pose as the
# guest's own services. A few of the helpers the agent starts still have to
# reach the host: its Bromure MCP servers and the plan driver. They ask agentd,
# which runs outside the sandbox, over this socket:
#
#     client → "bromure-vsock <port>\n"
#     agentd → "ok\n", then the bytes both ways, unchanged
#            → "err <reason>\n", then closes
#
# Only the ports in VSOCK_RELAY_PORTS. That adds nothing a confined process
# couldn't already say on those ports: the host tells MCP callers apart by what
# is in the stream (the hello line), never by where the connection came from.
# Outside a sandbox the helpers open AF_VSOCK themselves and never come here.
#
# Mode 0666 in /tmp, like the ssh-agent socket next to it: the confined
# workload may run under a uid of its own. Whoever could replace this socket
# could only intercept its own helpers' traffic -- every client is a process
# the workload started.
VSOCK_RELAY_PATH = "/tmp/bromure-vsock.sock"
# The browser, task-board, plan-stream, automations, infrastructure, delegation
# and Switchboard channels (SessionDisk's *VsockPort; a test keeps them equal).
VSOCK_RELAY_PORTS = frozenset((5830, 5831, 5832, 5833, 5834, 5835, 5836))
VSOCK_RELAY_HEADER_MAX = 64
VSOCK_RELAY_HEADER_TIMEOUT = 5.0
# At most this many relay clients at once, each holding two threads, a host
# connection and two descriptors: the socket is open to the workload, and
# agentd's threads and descriptors also serve the shell pool and every tab.
# Each agent tab keeps about five MCP connections, so this is ~25 agents.
# One more is answered "err busy" before anything is opened for it.
VSOCK_RELAY_MAX_CLIENTS = 128
# A relayed connection with no byte either way for this long is closed. The
# shims and the plan driver reconnect on a drop (and an MCP call in flight
# sends its reply long before this), so it costs a quiet tab nothing.
VSOCK_RELAY_IDLE = 30 * 60.0
# How often a relay pump wakes to look at the idle clock.
VSOCK_RELAY_TICK = 30.0


def _vsock_relay_port(conn):
    """The port a relay client asks for, or None for a malformed request."""
    conn.settimeout(VSOCK_RELAY_HEADER_TIMEOUT)
    line = b""
    while not line.endswith(b"\n"):
        if len(line) >= VSOCK_RELAY_HEADER_MAX:
            return None
        b = conn.recv(1)   # one at a time: nothing past the line is ours
        if not b:
            return None
        line += b
    conn.settimeout(None)
    parts = line.decode("ascii", "replace").split()
    if len(parts) != 2 or parts[0] != "bromure-vsock" or not parts[1].isdigit():
        return None
    return int(parts[1])


def _vsock_relay_handle(conn, connect=None):
    """Serve one relay client: check its port, connect, then splice."""
    if connect is None:
        def connect(port):
            return _vsock_connect(port, "relay:%d" % port)
    host = None
    try:
        try:
            port = _vsock_relay_port(conn)
        except OSError:
            port = None
        if port is None:
            _bridge_log("[relay] malformed request")
            _vsock_relay_reply(conn, b"err malformed request\n")
            return
        if port not in VSOCK_RELAY_PORTS:
            _bridge_log("[relay] refused host port %d" % port)
            _vsock_relay_reply(conn, b"err port not relayed\n")
            return
        try:
            host = connect(port)
        except Exception as e:
            _bridge_log("[relay] vsock connect to host:%d failed: %s" % (port, e))
            _vsock_relay_reply(conn, b"err host unreachable\n")
            return
        try:
            conn.sendall(b"ok\n")
        except OSError:
            return
        _vsock_relay_splice(conn, host)
    finally:
        for sock in (host, conn):
            if sock is not None:
                try:
                    sock.close()
                except OSError:
                    pass


def _vsock_relay_splice(conn, host, idle=None, tick=None):
    """Relay both ways until both sides have ended, or nothing has moved for
    `idle` seconds (VSOCK_RELAY_IDLE). An end of stream is passed on as a
    half-close, as `_bridge_pump` does (a shim sends its request, shuts its
    side, and reads the reply). On idle or an error both sockets are shut
    down, which also frees a send blocked on a peer that stopped reading."""
    idle = VSOCK_RELAY_IDLE if idle is None else idle
    tick = min(VSOCK_RELAY_TICK if tick is None else tick, idle)
    last = [time.monotonic()]
    done = threading.Event()
    lock = threading.Lock()
    ended = [0]

    def cut():
        done.set()
        for sock in (conn, host):
            try:
                sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass

    def stale():
        return time.monotonic() - last[0] >= idle

    def pump(src, dst):
        buf = bytearray(RELAY_CHUNK)
        view = memoryview(buf)
        poller = select.poll()
        poller.register(src, select.POLLIN | select.POLLHUP | select.POLLERR)
        try:
            while not done.is_set():
                if not poller.poll(int(tick * 1000)):
                    if stale():
                        cut()
                        return
                    continue
                n = src.recv_into(buf)
                if not n:
                    try:
                        dst.shutdown(socket.SHUT_WR)
                    except OSError:
                        pass
                    break
                last[0] = time.monotonic()
                dst.sendall(view[:n])
                last[0] = time.monotonic()
        except (OSError, ValueError):
            cut()
            return
        # This side has ended; the other may still be talking. Watch the idle
        # clock for it (no third thread) until it ends too.
        with lock:
            ended[0] += 1
            if ended[0] == 2:
                done.set()
        while not done.wait(tick):
            if stale():
                cut()

    # A send bounded too: with both peers sending and neither reading, both
    # pumps would sit in `sendall` with no one looking at the clock. Reads
    # only follow a poll that saw data, so this timeout never ends one.
    for sock in (conn, host):
        sock.settimeout(idle)
    t = threading.Thread(target=pump, args=(conn, host), daemon=True)
    t.start()
    pump(host, conn)
    t.join()


def _vsock_relay_reply(conn, line):
    try:
        conn.sendall(line)
    except OSError:
        pass


def vsock_relay_service(path=None):
    path = path or VSOCK_RELAY_PATH
    try:
        os.unlink(path)
    except FileNotFoundError:
        pass
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.bind(path)
    os.chmod(path, 0o666)
    s.listen(16)
    _bridge_log("[relay] listening on %s" % path)
    slots = threading.BoundedSemaphore(VSOCK_RELAY_MAX_CLIENTS)
    while True:
        conn, _addr = s.accept()
        if not slots.acquire(blocking=False):
            # Full: refused here, on the accepting thread, before any thread
            # or host connection exists for it.
            _bridge_log("[relay] %d clients already: refused one" % VSOCK_RELAY_MAX_CLIENTS)
            try:
                conn.settimeout(0.5)
                conn.sendall(b"err busy\n")
            except OSError:
                pass
            conn.close()
            continue

        def serve(conn=conn):
            try:
                _vsock_relay_handle(conn)
            finally:
                slots.release()
        threading.Thread(target=serve, daemon=True).start()

# ─────────────────── §5 claude-token (vsock 8446, credentials) ──────────────
# Connects to the host over vsock and answers read/write RPCs against
# ~/.claude/.credentials.json. Security invariant: real → host, fake → VM. The
# write path refuses any value that doesn't carry the brm- fake shape.
# Wire format: line-delimited JSON, one request/response per line, persistent
# connection, host pushes requests as needed.
CLAUDE_LOG_PATH = "/tmp/bromure-claude-token.log"


def _claude_log(msg):
    try:
        with open(CLAUDE_LOG_PATH, "a") as f:
            f.write("[%s] %s\n" % (time.strftime("%H:%M:%S"), msg))
    except Exception:
        pass


def _claude_read_credentials():
    """Pull (access, refresh) from the on-disk credentials JSON, or (None, None)
    if the file / oauth block is missing (what `claude login` not run looks
    like)."""
    try:
        with open(CLAUDE_CREDS_PATH, "r") as f:
            data = json.load(f)
    except FileNotFoundError:
        return None, None
    except (OSError, json.JSONDecodeError) as e:
        _claude_log("read failed: %s" % e)
        return None, None
    oauth = data.get("claudeAiOauth")
    if not isinstance(oauth, dict):
        return None, None
    access = oauth.get("accessToken")
    refresh = oauth.get("refreshToken")
    if isinstance(access, str) and isinstance(refresh, str):
        return access, refresh
    return None, None


def _claude_write_credentials(access, refresh):
    """Replace accessToken + refreshToken in-place, preserving every other
    field. Atomic via tempfile + rename."""
    if not (isinstance(access, str) and access.startswith(ACCESS_FAKE_PREFIX)):
        return False, "access token does not match fake prefix"
    if not (isinstance(refresh, str) and refresh.startswith(REFRESH_FAKE_PREFIX)):
        return False, "refresh token does not match fake prefix"

    try:
        os.makedirs(os.path.dirname(CLAUDE_CREDS_PATH), exist_ok=True)
        try:
            with open(CLAUDE_CREDS_PATH, "r") as f:
                doc = json.load(f)
        except FileNotFoundError:
            doc = {}
        except json.JSONDecodeError:
            return False, "existing credentials file is not valid JSON"
        oauth = doc.get("claudeAiOauth")
        if not isinstance(oauth, dict):
            oauth = {}
            doc["claudeAiOauth"] = oauth
        oauth["accessToken"] = access
        oauth["refreshToken"] = refresh

        target_dir = os.path.dirname(CLAUDE_CREDS_PATH) or "."
        fd, tmp = tempfile.mkstemp(prefix=".credentials.", suffix=".tmp",
                                   dir=target_dir)
        try:
            with os.fdopen(fd, "w") as f:
                json.dump(doc, f, indent=2)
                f.write("\n")
            os.chmod(tmp, 0o600)
            os.replace(tmp, CLAUDE_CREDS_PATH)
        except Exception:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise
        return True, None
    except Exception as e:
        _claude_log("write failed: %s" % e)
        return False, str(e)


def _claude_serve(conn):
    f = conn.makefile("rwb", buffering=0)
    while True:
        line = f.readline()
        if not line:
            return
        try:
            req = json.loads(line.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError):
            f.write(b'{"ok":false,"reason":"bad json"}\n')
            continue
        op = req.get("op")
        if op == "read":
            access, refresh = _claude_read_credentials()
            resp = {"ok": True, "access": access, "refresh": refresh}
        elif op == "write":
            access = req.get("access")
            refresh = req.get("refresh")
            ok, reason = _claude_write_credentials(access, refresh)
            resp = {"ok": ok}
            if not ok:
                resp["reason"] = reason
        else:
            resp = {"ok": False, "reason": "unknown op: %r" % op}
        f.write((json.dumps(resp) + "\n").encode("utf-8"))


def claude_token_service():
    while _RUNNING.is_set():
        s = None
        try:
            s = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
            s.connect((HOST_CID, CLAUDE_TOKEN_PORT))
            _claude_log("connected to host vsock %d" % CLAUDE_TOKEN_PORT)
            _claude_serve(s)
            _claude_log("connection closed by host")
        except (OSError, socket.error) as e:
            # Host hasn't opened the listener yet (or VM rebooted faster than
            # the host bridge instantiated). Back off briefly.
            if e.errno not in (errno.ECONNREFUSED, errno.ENOTCONN,
                               errno.ENETUNREACH):
                _claude_log("vsock error: %s" % e)
        finally:
            try:
                if s is not None:
                    s.close()
            except Exception:
                pass
        time.sleep(2)


# ─────────────────── §6 codex-token (vsock 8447, auth.json) ─────────────────
# Mirrors the Claude agent for Codex CLI's ~/.codex/auth.json tokens block.
CODEX_LOG_PATH = "/tmp/bromure-codex-token.log"


def _codex_log(msg):
    try:
        with open(CODEX_LOG_PATH, "a") as f:
            f.write("[%s] %s\n" % (time.strftime("%H:%M:%S"), msg))
    except Exception:
        pass


def _codex_is_jwt_fake(tok):
    if not isinstance(tok, str):
        return False
    parts = tok.split(".")
    if len(parts) != 3:
        return False
    return parts[2].startswith(JWT_SIG_FAKE_MARKER)


def _codex_is_refresh_fake(tok):
    if not isinstance(tok, str):
        return False
    return tok.startswith("rt_" + REFRESH_FAKE_MARKER + "-")


def _codex_read_credentials():
    try:
        with open(CODEX_CREDS_PATH, "r") as f:
            data = json.load(f)
    except FileNotFoundError:
        return None
    except (OSError, json.JSONDecodeError) as e:
        _codex_log("read failed: %s" % e)
        return None
    tokens = data.get("tokens")
    if not isinstance(tokens, dict):
        return None
    out = {
        "access": tokens.get("access_token"),
        "refresh": tokens.get("refresh_token"),
        "id_token": tokens.get("id_token"),
    }
    if not all(isinstance(v, str) for v in out.values()):
        return None
    return out


def _codex_write_credentials(access, refresh, id_token):
    if not _codex_is_jwt_fake(access):
        return False, "access token does not have brm-cdX-sig signature marker"
    if not _codex_is_refresh_fake(refresh):
        return False, "refresh token does not have brm-cdX-rfs marker"
    if not _codex_is_jwt_fake(id_token):
        return False, "id token does not have brm-cdX-sig signature marker"

    try:
        os.makedirs(os.path.dirname(CODEX_CREDS_PATH), exist_ok=True)
        try:
            with open(CODEX_CREDS_PATH, "r") as f:
                doc = json.load(f)
        except FileNotFoundError:
            doc = {}
        except json.JSONDecodeError:
            return False, "existing credentials file is not valid JSON"
        tokens = doc.get("tokens")
        if not isinstance(tokens, dict):
            tokens = {}
            doc["tokens"] = tokens
        tokens["access_token"] = access
        tokens["refresh_token"] = refresh
        tokens["id_token"] = id_token

        target_dir = os.path.dirname(CODEX_CREDS_PATH) or "."
        fd, tmp = tempfile.mkstemp(prefix="auth.", suffix=".tmp", dir=target_dir)
        try:
            with os.fdopen(fd, "w") as f:
                json.dump(doc, f, indent=2)
                f.write("\n")
            os.chmod(tmp, 0o600)
            os.replace(tmp, CODEX_CREDS_PATH)
        except Exception:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise
        return True, None
    except Exception as e:
        _codex_log("write failed: %s" % e)
        return False, str(e)


def _codex_serve(conn):
    f = conn.makefile("rwb", buffering=0)
    while True:
        line = f.readline()
        if not line:
            return
        try:
            req = json.loads(line.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError):
            f.write(b'{"ok":false,"reason":"bad json"}\n')
            continue
        op = req.get("op")
        if op == "read":
            t = _codex_read_credentials()
            if t is None:
                resp = {"ok": True, "access": None, "refresh": None,
                        "id_token": None}
            else:
                resp = {"ok": True, **t}
        elif op == "write":
            ok, reason = _codex_write_credentials(req.get("access"),
                                                  req.get("refresh"),
                                                  req.get("id_token"))
            resp = {"ok": ok}
            if not ok:
                resp["reason"] = reason
        else:
            resp = {"ok": False, "reason": "unknown op: %r" % op}
        f.write((json.dumps(resp) + "\n").encode("utf-8"))


def codex_token_service():
    while _RUNNING.is_set():
        s = None
        try:
            s = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
            s.connect((HOST_CID, CODEX_TOKEN_PORT))
            _codex_log("connected to host vsock %d" % CODEX_TOKEN_PORT)
            _codex_serve(s)
            _codex_log("connection closed by host")
        except (OSError, socket.error) as e:
            if e.errno not in (errno.ECONNREFUSED, errno.ENOTCONN,
                               errno.ENETUNREACH):
                _codex_log("vsock error: %s" % e)
        finally:
            try:
                if s is not None:
                    s.close()
            except Exception:
                pass
        time.sleep(2)


# ─────────────────── §7 loopback-relay (vsock 5010, OAuth callback) ─────────
# Lets the macOS host reach a loopback server the guest opened on
# 127.0.0.1:<port> — e.g. the redirect listener an OAuth CLI starts for its
# redirect_uri. The host opens the login URL in the *host* browser and, for the
# callback, connects here over vsock and asks us to splice to 127.0.0.1:<port>.
# Protocol (vsock 5010 — guest listens, host connects):
#     host -> guest:  "<target-port>\n"  (ASCII, newline-terminated)
#     then raw bytes spliced bidirectionally with 127.0.0.1:<target-port>.
# One vsock connection == one forwarded TCP connection.
LOOPBACK_STATUS_LOG = os.path.join(OUTBOX, "loopback-relay.log")


def _loopback_log(*parts):
    msg = " ".join(str(p) for p in parts)
    print("loopback-relay:", msg, file=sys.stderr, flush=True)
    try:
        with open(LOOPBACK_STATUS_LOG, "a") as f:
            f.write("%s %s\n" % (time.strftime("%H:%M:%S"), msg))
    except OSError:
        pass


def _loopback_connect(port):
    """Connect to the CLI's callback listener. Try IPv4 127.0.0.1 first (what
    the redirect_uri advertises), then IPv6 ::1 — some runtimes bind only the
    v6 loopback for `localhost`."""
    last = None
    for family, host in ((socket.AF_INET, "127.0.0.1"),
                         (socket.AF_INET6, "::1")):
        sock = None
        try:
            sock = socket.socket(family, socket.SOCK_STREAM)
            sock.settimeout(5)
            sock.connect((host, port))
            sock.settimeout(None)
            return sock, host
        except OSError as exc:
            last = exc
            if sock is not None:
                try:
                    sock.close()
                except OSError:
                    pass
    raise last if last else OSError("no loopback family")


def _loopback_pipe(src, dst, label=None):
    moved = [0]

    def first_line(chunk):
        head = chunk.split(b"\r\n", 1)[0][:160].decode("latin1", "replace")
        _loopback_log("%s first line: %r" % (label, head))

    try:
        _relay(src, dst, on_first=first_line if label else None, moved=moved)
    except OSError as exc:
        if label:
            _loopback_log("%s pipe error after %dB: %s" % (label, moved[0], exc))
    finally:
        if label:
            _loopback_log("%s done, %dB" % (label, moved[0]))
        try:
            dst.shutdown(socket.SHUT_WR)
        except OSError:
            pass


def _loopback_handle_udp(vs, rest, target_host="127.0.0.1"):
    """UDP tunnel mode (fat-client system-wide utun, and the Kubernetes load
    balancer's UDP Services). The host multiplexes all UDP to this guest over
    one vsock connection; each datagram is framed
        [u16 bodyLen][u32 srcIP][u16 srcPort][u16 dstPort][payload]
    We keep one UDP socket per (srcIP, srcPort, dstPort) connected to
    <target_host>:<dstPort> (127.0.0.1 unless the "UDP <ipv4>" header form
    named another address, e.g. this node's own IP for a NodePort), send the
    payload, and frame replies back the same way.
    """
    import struct
    socks = {}          # (srcIP, srcPort, dstPort) -> connected UDP socket
    socks_lock = threading.Lock()
    vs_lock = threading.Lock()

    def reader(key, us):
        srcip, srcport, dstport = key
        try:
            while True:
                try:
                    data = us.recv(65535)   # b'' is a zero-length datagram, NOT EOF
                except OSError:
                    break                    # idle timeout or socket error → reap
                body = struct.pack("!IHH", srcip, srcport, dstport) + data
                with vs_lock:
                    try:
                        vs.sendall(struct.pack("!H", len(body)) + body)
                    except OSError:
                        break
        finally:
            with socks_lock:
                if socks.get(key) is us:
                    del socks[key]       # so a recurring flow re-dials cleanly
            try:
                us.close()
            except OSError:
                pass

    buf = rest
    try:
        while True:
            while len(buf) < 2:
                chunk = vs.recv(65536)
                if not chunk:
                    return
                buf += chunk
            (bodylen,) = struct.unpack("!H", buf[:2])
            while len(buf) < 2 + bodylen:
                chunk = vs.recv(65536)
                if not chunk:
                    return
                buf += chunk
            body, buf = buf[2:2 + bodylen], buf[2 + bodylen:]
            if len(body) < 8:
                continue
            srcip, srcport, dstport = struct.unpack("!IHH", body[:8])
            payload = body[8:]
            key = (srcip, srcport, dstport)
            with socks_lock:
                us = socks.get(key)
            if us is None:
                ns = None
                try:
                    ns = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                    ns.settimeout(120)
                    ns.connect((target_host, dstport))
                except OSError as exc:
                    _loopback_log("udp socket %s:%d failed: %s" % (target_host, dstport, exc))
                    if ns is not None:
                        try:
                            ns.close()
                        except OSError:
                            pass
                    continue     # never tears down the whole tunnel
                us = ns
                with socks_lock:
                    socks[key] = us
                threading.Thread(target=reader, args=(key, us), daemon=True).start()
            try:
                us.send(payload)
            except OSError:
                pass
    finally:
        with socks_lock:
            remaining = list(socks.values())
            socks.clear()
        for us in remaining:
            try:
                us.close()
            except OSError:
                pass
        try:
            vs.close()
        except OSError:
            pass


def _loopback_handle(vs):
    # Read the newline-terminated target port that prefixes the stream.
    buf = b""
    try:
        while b"\n" not in buf:
            chunk = vs.recv(64)
            if not chunk:
                vs.close()
                return
            buf += chunk
            # The cap only applies while we still haven't seen the newline — the
            # host may coalesce the "<port>\n" header with the start of the
            # request in one segment, so buf legitimately exceeds the cap once
            # the newline has arrived.
            if b"\n" not in buf and len(buf) > MAX_PORT_HEADER:
                vs.close()
                return
    except OSError:
        vs.close()
        return

    line, _, rest = buf.partition(b"\n")
    if line.strip().startswith(b"UDP"):
        # "UDP\n" → 127.0.0.1 targets; "UDP <ipv4>\n" → that address.
        parts = line.strip().split()
        udp_host = "127.0.0.1"
        if len(parts) > 1:
            try:
                ipaddress.IPv4Address(parts[1].decode("ascii", "replace"))
                udp_host = parts[1].decode("ascii")
            except (ValueError, ipaddress.AddressValueError):
                vs.close()
                return
        _loopback_handle_udp(vs, rest, udp_host)
        return
    target_host = None
    header = line.strip().decode("ascii", "replace")
    if ":" in header:
        # "<ipv4>:<port>" — relay to an arbitrary address reachable from this
        # guest (the Kubernetes load balancer: host LAN listener → this node →
        # a Service's NodePort). Only dotted-quad targets, never names.
        host_part, _, port_part = header.rpartition(":")
        try:
            ipaddress.IPv4Address(host_part)
            port = int(port_part)
        except (ValueError, ipaddress.AddressValueError):
            vs.close()
            return
        target_host = host_part
    else:
        try:
            port = int(header)
        except ValueError:
            vs.close()
            return
    if not (1 <= port <= 65535):
        vs.close()
        return

    try:
        if target_host is not None:
            tcp = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            tcp.settimeout(10)
            tcp.connect((target_host, port))
            tcp.settimeout(None)
            host = target_host
        else:
            tcp, host = _loopback_connect(port)
    except OSError as exc:
        # Nothing is listening on 127.0.0.1:<port>. Two very different cases:
        #
        #  * An OAuth callback whose single-shot listener (grok/claude login) has
        #    already received the code and shut down; the browser opens parallel /
        #    retry connections and the late ones land here. Return a tidy "Login
        #    complete" 200 so registration finishes cleanly (NEVER regress this).
        #  * An ordinary forward to a port whose server simply isn't running (a
        #    dev server that's down, or bound only to the VM's LAN IP not
        #    loopback). Returning a fake 200 here is actively misleading — the
        #    caller must see a real error.
        #
        # Distinguish by peeking the request: OAuth callbacks carry code=/state=
        # or hit /callback|/oauth. Be generous (favor the tidy page) so a real
        # login is never broken; a dev server rarely sends those on its first line.
        peek = rest
        if not peek:
            try:
                vs.settimeout(0.5)
                peek = vs.recv(2048)
            except OSError:
                peek = b""
            finally:
                try:
                    vs.settimeout(None)
                except OSError:
                    pass
        head = peek[:512].lower()
        is_oauth = (b"code=" in head or b"state=" in head
                    or b"/callback" in head or b"/oauth" in head or b"/auth" in head)
        if is_oauth:
            _loopback_log("callback for port %d: listener gone (%s); synthetic 200"
                          % (port, exc))
            body = ("<!doctype html><html><body style=\"font-family:-apple-system,"
                    "sans-serif;text-align:center;margin-top:4em\"><h2>Login "
                    "complete</h2><p>You can close this tab and return to the "
                    "terminal.</p></body></html>").encode("utf-8")
            resp = (b"HTTP/1.1 200 OK\r\n"
                    b"Content-Type: text/html; charset=utf-8\r\n"
                    b"Connection: close\r\n"
                    b"Content-Length: " + str(len(body)).encode() + b"\r\n\r\n"
                    + body)
        else:
            _loopback_log("forward to port %d failed (%s); nothing listening — 502"
                          % (port, exc))
            body = ("<!doctype html><html><body style=\"font-family:-apple-system,"
                    "sans-serif;text-align:center;margin-top:4em\"><h2>No service on "
                    "port %d</h2><p>Nothing is listening on 127.0.0.1:%d in this "
                    "workspace. If this is your dev server, make sure it is running "
                    "and bound to 0.0.0.0 (or 127.0.0.1) — binding only to the VM's "
                    "LAN IP leaves it unreachable here.</p></body></html>"
                    % (port, port)).encode("utf-8")
            resp = (b"HTTP/1.1 502 Bad Gateway\r\n"
                    b"Content-Type: text/html; charset=utf-8\r\n"
                    b"Connection: close\r\n"
                    b"Content-Length: " + str(len(body)).encode() + b"\r\n\r\n"
                    + body)
        try:
            vs.sendall(resp)
        except OSError:
            pass
        vs.close()
        return

    # Any bytes that arrived after the port header belong to the TCP side.
    if rest:
        try:
            tcp.sendall(rest)
        except OSError:
            vs.close()
            tcp.close()
            return

    req_line = (rest.split(b"\r\n", 1)[0][:160].decode("latin1", "replace")
                if rest else "(none yet)")
    _loopback_log("callback for port %d: forwarding via %s; request: %r"
                  % (port, host, req_line))
    # Browser→CLI (request body, if any) on a thread; CLI→browser (response) in
    # the foreground with logging so we capture the CLI's status line.
    t = threading.Thread(target=_loopback_pipe, args=(vs, tcp),
                         kwargs={"label": "req[%d]" % port}, daemon=True)
    t.start()
    _loopback_pipe(tcp, vs, label="resp[%d]" % port)
    t.join(timeout=1)
    # Closing alone does nothing while the other thread waits in recv(): the
    # host never heard the end, and a page that ends with its connection
    # (HTTP/1.0, no Content-Length) went on loading.
    try:
        vs.shutdown(socket.SHUT_RDWR)
    except OSError:
        pass
    try:
        vs.close()
    except OSError:
        pass
    try:
        tcp.close()
    except OSError:
        pass


def loopback_relay_service():
    _loopback_log("starting (pid %d, python %s)"
                  % (os.getpid(), sys.version.split()[0]))
    srv = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((socket.VMADDR_CID_ANY, LOOPBACK_VSOCK_PORT))
    srv.listen(8)
    _loopback_log("listening on vsock port %d" % LOOPBACK_VSOCK_PORT)
    while True:
        try:
            conn, _ = srv.accept()
        except OSError:
            continue
        threading.Thread(target=_loopback_handle, args=(conn,),
                         daemon=True).start()


# ─────────────────── §8 Tab engine (tmux session + roster + commands) ───────
# Behaviour-exact port of Profile.swift's tabAgentContent. tabs.txt and the
# outbox marker files are parsed by the macOS host, so their formats must not
# drift. The kitty foreground loop and the openbox HOSTKEY marker-bounce are
# NOT ported (headless).

# One-shot-per-process reboot signal guard (the shell's REBOOT_SIGNALLED; the
# host dedupes the marker write, so a single shared flag is behaviour-equal).
_REBOOT_SIGNALLED = threading.Event()

# ── subprocess helpers ──────────────────────────────────────────────────────
_DEVNULL = subprocess.DEVNULL


# Bromure's own housekeeping, run as agentd rather than as the workload.
#
# `_capture` routes everything through `_ws_run`, which is right for `git -C
# <workdir>` and wrong for `df -kP /`. The status loops read the MACHINE, not the
# workspace: disk, ports, docker, mounts, the default route. Running them inside
# the sandbox produced a `sandbox_denied` every couple of seconds, forever --
# 33 of the first 59 timeline rows after boot were Bromure asking itself how much
# disk was left, and they fed the host's drift score. That noise is precisely
# what hides an agent probing its walls, which is the thing the events exist for.
#
# The distinction is not "confined vs unconfined". It is **whose activity is
# this**: the sentry tags every event with `sandboxed`, keyed on the cgroup, so a
# housekeeping command that runs outside it is already distinguishable by the
# host. Keeping them inside made Bromure's own polling indistinguishable from the
# agent's -- same comm, same cgroup, same uid.
#
# The bar for using this: **the command's behaviour must not be influenceable by
# workspace content.** Fixed argv, no path from a workdir, and no configuration
# file the agent can write. `git`, `tmux`, anything under a workdir and anything
# reading the home stays on `_ws_run`.
_SYS_REASONS_LOGGED = set()

# The last privileged `ss` output, keyed on the socket set with the process
# column stripped. See ports_loop_service.
_PORTS_CACHE = {}


def _sys_env():
    """Environment for housekeeping commands.

    `DOCKER_CONFIG` is pinned at a root-owned directory when the supervisor made
    one. `docker` reads `~/.docker/config.json`, which lives in the agent's home:
    `credsStore`, `credHelpers` and `cliPluginsExtraDirs` are all exec vectors,
    and running docker unconfined with an agent-written config would hand back
    exactly the deputy problem `_ws_run` exists to close.

    The subcommands actually used here -- `ps`, `stats`, `images`, `top`,
    `volume ls/inspect` -- are builtins, and none of them consults a credential
    helper or loads a CLI plugin, so this is defence in depth rather than the
    load-bearing part. It costs one environment variable.
    """
    env = dict(os.environ)
    pinned = os.path.join(SANDBOX_RUN_DIR, "agentd-docker-config")
    if os.path.isdir(pinned):
        env["DOCKER_CONFIG"] = pinned
    return env


# A dockerd that hangs must not take the status loop with it.
DOCKER_STATUS_TIMEOUT = 20.0


def _sys_capture_docker(args, timeout=DOCKER_STATUS_TIMEOUT, failed=""):
    """The docker status loops. See `_sys_env` for why DOCKER_CONFIG is pinned."""
    return _sys_capture(args, "docker status", timeout=timeout, failed=failed)


def _sys_capture(args, reason, timeout=None, failed=""):
    """Run one housekeeping command as agentd and return its stdout, or
    `failed` when it couldn't run or didn't end in time.

    `reason` is mandatory and logged ONCE per reason, not per call: these run in
    two-second loops, and a line each would be its own kind of noise.
    """
    if _SANDBOX.get("control_socket") and reason not in _SYS_REASONS_LOGGED:
        _SYS_REASONS_LOGGED.add(reason)
        log("sandbox", "housekeeping runs outside the sandbox (%s): %s"
            % (reason, " ".join(args[:3])))
    try:
        p = subprocess.run(_harden_argv(args), capture_output=True, text=True,
                           timeout=timeout, env=_sys_env())
        return p.stdout
    except Exception:
        return failed


def _capture(args, timeout=None):
    """Run args, return stdout (str). '' on any failure.

    Goes through _ws_run, so every caller that reads from a workspace -- and
    almost all of them run `git -C <workdir>` -- is confined under a sandbox
    without each call site having to remember.
    """
    try:
        return _ws_run(args, capture_output=True, text=True,
                       timeout=timeout).stdout
    except SandboxRoutingError:
        raise          # a programming error; swallowing it hides the hole
    except Exception:
        return ""


# Every tmux invocation is bounded. Without a sandbox agentd owns the server and
# a blocked client is a bug we would see; WITH one it is talking to a socket owned
# by another process, and a wedged server used to hang agentd's startup
# indefinitely -- which is how a strict workspace came up with no shell
# connection and no way to look at it.
TMUX_TIMEOUT = 15.0


# tmux refuses any client whose uid is not the SERVER's uid. The check is in the
# server, on accept, against the peer credentials the kernel reports -- so it is
# unaffected by the socket's ownership or its mode. Measured on tmux 3.4: a 0666
# socket, chowned to the client's own uid, is still answered with
# "access not allowed".
#
# While the workload ran as the workspace user this never came up, because agentd
# and the server shared a uid. The first `run_as_user: sandbox` workspace was a
# different machine: the supervisor started a perfectly good server as uid 999,
# agentd could not speak to it at all, and the workspace had no session and no
# error. Two details made that hard to see from either side:
#
#   * `has-session` prints "access not allowed" and exits **0**, so the probe
#     that was meant to detect a missing session reported a healthy one;
#   * nothing else agentd runs says the word "uid".
#
# So: when the server's uid is not ours, every tmux CLIENT command runs through
# the supervisor's `exec` op, which is already the thing that runs commands as the
# workload. And the refusal is detected explicitly, because a check that silently
# reads as success is how this cost a shipping round.

_TMUX_REFUSED = "access not allowed"


def _tmux_uid_mismatch():
    """True when the tmux server runs as a uid that is not ours."""
    uid = (_SANDBOX.get("run_as") or {}).get("uid")
    return isinstance(uid, int) and uid != os.getuid()


def _tmux_client(args, timeout=None):
    """One tmux client command, run as the server's uid when that is not ours."""
    timeout = TMUX_TIMEOUT if timeout is None else timeout
    if _tmux_uid_mismatch() and _SANDBOX.get("control_socket"):
        return _ws_run(args, capture_output=True, text=True, timeout=timeout)
    return subprocess.run(args, capture_output=True, text=True, timeout=timeout)


def _tmux_was_refused(result):
    return bool(result is not None and result.stderr
                and _TMUX_REFUSED in result.stderr)


def _tmux(*args):
    try:
        result = _tmux_client([*_tmux_argv(), *args])
        if _tmux_was_refused(result):
            log("tabs", "tmux %s refused by the server: %s"
                % (args[0] if args else "?", result.stderr.strip()))
            return subprocess.CompletedProcess(args, 1, "", result.stderr)
        return result
    except subprocess.TimeoutExpired:
        log("tabs", "tmux %s timed out after %.0fs" % (args[0] if args else "?",
                                                       TMUX_TIMEOUT))
        return subprocess.CompletedProcess(args, 1, "", "")
    except OSError:
        # tmux binary missing / transient exec failure — behave like a failed
        # command so callers fall through to their has-session guard rather than
        # crash-looping the roster service.
        return subprocess.CompletedProcess(args, 1, "", "")


def _tmux_ok(*args):
    try:
        # Not `stderr=_DEVNULL`: a refusal has to be READ, because tmux exits 0
        # after printing it and `_has_session` is built on this.
        result = _tmux_client([*_tmux_argv(), *args])
        return result.returncode == 0 and not _tmux_was_refused(result)
    except subprocess.TimeoutExpired:
        log("tabs", "tmux %s timed out after %.0fs" % (args[0] if args else "?",
                                                       TMUX_TIMEOUT))
        return False
    except Exception:
        return False


# What tmux itself says when the session, or its whole server, is gone.
# (Not every "error connecting": a server too busy to accept is still there.)
_TMUX_GONE = re.compile(r"can't find session|no server running|no sessions|"
                        r"error connecting to .*\((No such file or directory|Connection refused)\)")


def _session_state():
    """True: the session is there. False: tmux says it's gone. None: the probe
    couldn't tell (timed out, no memory to fork, refused), which must never be
    read as gone: the VM powers off on that."""
    p = _tmux("has-session", "-t", TMUX_S)
    if p.returncode == 0:
        return True
    return False if _TMUX_GONE.search(p.stderr or "") else None


def _has_session():
    return _session_state() is True


def _new_window(command=None, cwd=None, env=None, background=False):
    """tmux new-window -P -F '#{window_id}' … → window id ('' on failure).
    background=True adds -d so the new window doesn't become the active tab
    (for windows the daemon opens on its own, not on a user action).

    Always APPEND at the end (`-a -t {end}`): a plain `-t <session>` new-window
    fills the lowest free index, so after a close it REUSES a freed low index and
    lands in front. The mirror keys its per-window state (terminal surface, and
    the reader's transcript cache) by the tmux window index, so a reused index
    made the new window inherit the previous occupant's rich-mode content and
    agent status. Appending past the highest index keeps every existing window's
    index (identity) stable and hands the new window a fresh, never-cached index.
    It also puts the new terminal at the back, which is where users expect it."""
    args = [*_tmux_argv(), "new-window", "-a", "-P", "-F", "#{window_id}",
            "-t", "%s:{end}" % TMUX_S]
    if background:
        args.append("-d")
    if cwd:
        args += ["-c", cwd]
    if env:
        env = dict(env)
        # Tool-launching window (worktree/automation/PR/resolve): also pass
        # the intended start dir. The managed .bashrc cd's there right
        # before starting the agent, so it always begins at the checkout
        # root even if something moved the shell after tmux's -c.
        if cwd and "BROMURE_AC_WT_TOOL" in env:
            env.setdefault("BROMURE_AC_WT_DIR", cwd)
        for k, v in env.items():
            args += ["-e", "%s=%s" % (k, v)]
    if command is not None:
        args.append(command)
    try:
        p = _tmux_client(args, timeout=TMUX_TIMEOUT)
        if _tmux_was_refused(p):
            log("tabs", "new-window refused by the server: %s" % p.stderr.strip())
            return ""
        return p.stdout.strip()
    except Exception:
        return ""


def _set_window_option(win, name, value):
    try:
        _tmux_client([*_tmux_argv(), "set-option", "-w", "-t", win, name, value])
    except Exception:
        pass


def _b64d(s):
    """base64 -d, returning '' on failure (matches the shell pipeline).

    "-" is the host's placeholder for an EMPTY field: base64("") is the empty
    string, which the whitespace split in `_fields` would drop, shifting every
    later field one slot left. The host (GuestCommand.arg) sends "-" instead.
    """
    if not s or s == "-":
        return ""
    try:
        return base64.b64decode(s).decode("utf-8", "replace")
    except Exception:
        return ""


def _b64e(s):
    return base64.b64encode(s.encode("utf-8")).decode("ascii")


def _sp(s):
    """First-space split, mirroring shell ${x%% *} / ${x#* }. When there is no
    space both halves equal the original (as the shell parameter expansions do).
    """
    i = s.find(" ")
    if i < 0:
        return s, s
    return s[:i], s[i + 1:]


# ── the agents' own config files ────────────────────────────────────────────
# Tabs, tasks and automations launch on threads of their own (_bg), and each
# edits ~/.claude.json, settings.json, config.toml...: one read-modify-write at
# a time, or the later one drops what the earlier one added (a lost trust entry
# stops an unattended run at a dialog). Reentrant: seeding calls the others.
_CONFIG_LOCK = threading.RLock()


def _config_locked(fn):
    @functools.wraps(fn)
    def locked(*args, **kwargs):
        with _CONFIG_LOCK:
            return fn(*args, **kwargs)
    return locked


def _replace_file(path, text, mode=None):
    """Write `path` whole, through a temp file no other writer shares. Without
    `mode` the file keeps the one it has. A link stays one: what it points at
    is replaced."""
    path = os.path.realpath(path)
    if mode is None:
        try:
            mode = stat.S_IMODE(os.stat(path).st_mode)
        except OSError:
            mode = 0o644
    tmp = "%s.tmp.%d.%d" % (path, os.getpid(), threading.get_ident())
    try:
        with open(tmp, "w") as f:
            f.write(text)
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except OSError:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


# ── atomic outbox publishing ────────────────────────────────────────────────
def _atomic_publish(tmp_name, final_name, content):
    """Write content to a temp file then mv -f to OUTBOX/final_name.

    The temp name is this writer's own: threads publishing at once (two
    automation runs refused together) shared one, so one could rename the
    other's half-written file into place."""
    tmp = os.path.join(OUTBOX, "%s.%d.%d" % (tmp_name, os.getpid(), threading.get_ident()))
    dst = os.path.join(OUTBOX, final_name)
    try:
        with open(tmp, "w") as f:
            f.write(content)
        os.replace(tmp, dst)
        return True
    except OSError:
        return False


# One-shot reports the host reads and deletes get a file each: a shared name
# kept only the last of two published together, and the host's delete could
# remove one it never read (Finding CWE-362, "Concurrent guest refusals share
# one worktree-error file, so one run stays a finished review").
_ONE_SHOT_SEQ = itertools.count()


def _one_shot_name(stem):
    return "%s-%d-%d-%d.txt" % (stem, time.time_ns(), os.getpid(), next(_ONE_SHOT_SEQ))


def docker_err(msg):
    _atomic_publish(".docker-error.tmp", _one_shot_name("docker-error"), msg)


# The automation run a refusal belongs to (set by _automation_run): its slug
# rides on the error's first line, so the host marks that run failed rather
# than leaving it "launched" (Finding CWE-670, "A review whose base cannot be
# fetched is recorded as a successful launch").
_RUN_CTX = threading.local()


def worktree_err(msg):
    slug = getattr(_RUN_CTX, "slug", None)
    _atomic_publish(".worktree-error.tmp", _one_shot_name("worktree-error"),
                    ("run-slug: %s\n" % slug if slug else "") + msg)


def docker_run_status(state, image, done, total):
    _atomic_publish(".docker-run-status.tmp", "docker-run-status.txt",
                    "%s\t%s\t%s\t%s" % (state, image, done, total))


def docker_run_status_clear():
    _atomic_publish(".docker-run-status.tmp", "docker-run-status.txt", "")


# ── reboot detection (port of reboot_pending / signal_reboot_if_pending) ─────
def reboot_pending():
    """True while systemd is taking the system down for a *reboot*."""
    # User-level query first: succeeds while dbus is up (the common case).
    try:
        p = subprocess.run(["systemctl", "list-jobs", "--no-legend"],
                           capture_output=True, text=True)
        if p.returncode == 0:
            return "reboot.target" in p.stdout
    except Exception:
        pass
    # dbus already down (late shutdown): root systemctl falls back to systemd's
    # private socket, which answers until the very end.
    try:
        if not _have_sudo():
            return ""
        p = subprocess.run(["sudo", "-n", "systemctl", "list-jobs",
                           "--no-legend"], capture_output=True, text=True)
        if "reboot.target" in p.stdout:
            return True
    except Exception:
        pass
    try:
        rl = _sys_capture(["runlevel"], "systemd runlevel")
        parts = rl.split()
        return len(parts) >= 2 and parts[1] == "6"
    except Exception:
        return False


def signal_reboot_if_pending():
    """Drop the one-shot reboot marker if the OS is rebooting. Idempotent."""
    if _REBOOT_SIGNALLED.is_set():
        return True
    if reboot_pending():
        log("tabs", "reboot detected — signalling host to relaunch")
        try:
            open(os.path.join(OUTBOX, "reboot-intent"), "w").close()
        except OSError:
            pass
        try:
            os.sync()
        except Exception:
            pass
        _REBOOT_SIGNALLED.set()
        return True
    return False


# ── worktree registry + helpers ─────────────────────────────────────────────
def _wt_registry(repo_name):
    return os.path.join(os.path.expanduser("~"), ".bromure", "worktrees",
                        repo_name, ".registry")


@_config_locked
def _wt_registry_add(repo_name, branch, parent, display, tool):
    reg = _wt_registry(repo_name)
    try:
        os.makedirs(os.path.dirname(reg), exist_ok=True)
    except OSError:
        return
    try:
        with open(reg, "a") as f:
            f.write("%s%s%s%s%s%s%s\n" % (branch, US, parent, US, display,
                                          US, tool))
    except OSError:
        pass


@_config_locked
def _wt_registry_del(repo_name, branch):
    reg = _wt_registry(repo_name)
    if not os.access(reg, os.R_OK):
        return
    try:
        with open(reg, "r") as f:
            lines = f.readlines()
    except OSError:
        return
    kept = []
    for line in lines:
        fields = line.rstrip("\n").split(US)
        r_branch = fields[0] if fields else ""
        # Skip (drop) lines with an empty branch OR a matching branch.
        if not r_branch or r_branch == branch:
            continue
        r_parent = fields[1] if len(fields) > 1 else ""
        r_display = fields[2] if len(fields) > 2 else ""
        r_tool = fields[3] if len(fields) > 3 else ""
        kept.append("%s%s%s%s%s%s%s\n" % (r_branch, US, r_parent, US,
                                          r_display, US, r_tool))
    try:
        _replace_file(reg, "".join(kept))
    except OSError:
        pass


def _read_registry(repo_name):
    """Yield (branch, parent, display, tool) tuples from a repo's registry."""
    reg = _wt_registry(repo_name)
    if not os.access(reg, os.R_OK):
        return []
    rows = []
    try:
        with open(reg, "r") as f:
            for line in f:
                if line.endswith("\n"):
                    line = line[:-1]
                fields = line.split(US, 3)
                while len(fields) < 4:
                    fields.append("")
                rows.append(tuple(fields[:4]))
    except OSError:
        return []
    return rows


def _worktree_dir_for_branch(root, branch):
    """Resolve a branch's checkout dir from `git worktree list --porcelain`
    (empty if the branch isn't checked out anywhere). The main worktree matches
    too."""
    out = _capture(["git", "-C", root, "worktree", "list", "--porcelain"])
    target = "refs/heads/" + branch
    cur = ""
    for line in out.splitlines():
        if line.startswith("worktree "):
            cur = line[len("worktree "):]
        elif line.startswith("branch "):
            parts = line.split()
            if len(parts) >= 2 and parts[1] == target:
                return cur
    return ""


def _worktree_main_root(cwd):
    """First `worktree <dir>` line = the primary checkout (never a worktree)."""
    out = _capture(["git", "-C", cwd, "worktree", "list", "--porcelain"])
    for line in out.splitlines():
        if line.startswith("worktree "):
            return line[len("worktree "):]
    return ""


def _worktree_include(main_root, wt_dir):
    """Copy files listed in the repo's .worktreeinclude into a fresh worktree.

    git worktree add makes a clean checkout, so gitignored config agents rely on
    (.env, local tokens) is absent. Each non-comment line is a path relative to
    the main worktree root; copied only when it exists there and isn't already
    in the new checkout.
    """
    inc = os.path.join(main_root, ".worktreeinclude")
    if not os.access(inc, os.R_OK):
        return
    try:
        with open(inc, "r") as f:
            pats = f.read().splitlines()
    except OSError:
        return
    for pat in pats:
        if pat == "" or pat.startswith("#"):
            continue
        src = os.path.join(main_root, pat)
        dst = os.path.join(wt_dir, pat)
        if not os.path.exists(src):
            continue
        if os.path.exists(dst):
            continue
        try:
            os.makedirs(os.path.dirname(dst), exist_ok=True)
        except OSError:
            continue
        try:
            subprocess.run(["cp", "-a", src, dst], stdout=_DEVNULL,
                           stderr=_DEVNULL)
        except Exception:
            pass


# One branch per line ("wt/<slug>"): the host's automation runs.
_RETIRED_WORKTREES = "/mnt/bromure-meta/retired-worktrees.txt"

# At most this many worktree tabs come back per repo per boot (the newest
# registered): each one starts an agent, and a registry left full of old
# branches must not bring back dozens of them at once and exhaust the guest.
_WT_RESTORE_MAX = 6


def _restore_worktrees(repo_root, repo_name):
    """Reboot restore: re-open a tab for each registered worktree of this repo
    that still exists on disk and isn't already open. Once per boot per repo
    (marker in /tmp, cleared by a reboot)."""
    rows = _read_registry(repo_name)
    if not rows:
        return
    # Branches the host knows were automation runs (registered before runs
    # stopped registering): drop them instead of reopening every day's run.
    try:
        with open(_RETIRED_WORKTREES) as f:
            retired = set(l.strip() for l in f if l.strip())
    except OSError:
        retired = set()
    def _is_retired(b):
        # Exact, or with the -N suffix a taken branch name gets.
        base, _, n = b.rpartition("-")
        return b in retired or (n.isdigit() and base in retired)
    if retired:
        for r_branch, _p, _d, _t in rows:
            if _is_retired(r_branch):
                _wt_registry_del(repo_name, r_branch)
        rows = [r for r in rows if not _is_retired(r[0])]
    safe = re.sub(r"[^A-Za-z0-9._-]", "_", repo_name)
    marker = "/tmp/.bromure-wt-restored-" + safe
    if os.path.exists(marker):
        return
    try:
        open(marker, "w").close()
    except OSError:
        pass
    open_branches = set(
        _capture([*_tmux_argv(), "list-windows", "-t", TMUX_S, "-F",
                  "#{@worktree}"]).splitlines())
    restored = 0
    for r_branch, r_parent, r_display, r_tool in reversed(rows):
        if not r_branch:
            continue
        if r_branch in open_branches:   # already open
            continue
        if restored >= _WT_RESTORE_MAX:
            break
        wdir = _worktree_dir_for_branch(repo_root, r_branch)
        if not wdir or not os.path.isdir(wdir):   # git worktree gone
            continue
        # -d (background): this runs off the roster loop, not a user
        # action — the restored tabs must not steal focus from the
        # terminal the user is typing in.
        win = _new_window(command="bash -l", cwd=wdir,
                          env={"BROMURE_AC_WT_TOOL": r_tool},
                          background=True)
        if not win:
            continue
        _set_window_option(win, "@worktree", r_branch)
        _set_window_option(win, "@parent_branch", r_parent)
        _set_window_option(win, "@root_repo", repo_root)
        _set_window_option(win, "@label", r_tool)
        _set_window_option(win, "@display", r_display)
        restored += 1


# Per-tool CLI flags that make an unattended run skip the tool's interactive
# "do you trust this folder" / permission gate. Only ever applied to
# automation launches (never manual worktrees). Kept here — with the rest of
# the launch logic — rather than in the profile's persisted .bashrc, so the
# dangerous strings live in the fresh-staged daemon, not the user's home.
#
# Deliberately NO "kimi" entry: `kimi --prompt` (the form the launcher uses
# for an unattended run) already runs in permission mode "auto" with an
# auto-approving handler, and the CLI hard-ERRORS if --prompt is combined
# with --yolo/--auto. An entry here would break every kimi automation.
_YOLO_FLAGS = {
    "claude": "--dangerously-skip-permissions",
    # Codex's "Update available" dialog is off via config.toml
    # (_pretrust_codex writes check_for_update_on_startup = false) — never a
    # `-c` override here: any `-c` makes Codex 0.157 run without its shared
    # background server and show a permanent warning banner.
    "codex": "--dangerously-bypass-approvals-and-sandbox",
    # omp: --auto-approve skips every tool-approval prompt (verified accepted
    # alongside its positional message; also has --approval-mode yolo).
    "omp": "--auto-approve",
    # grok: without it a fix/automation run asks before every command (the
    # .bashrc wrapper's Ask default) — it passes --always-approve through.
    "grok": "--always-approve",
    # hermes: --yolo bypasses its dangerous-command approval prompts (a
    # global flag, before the `chat` subcommand the launcher adds). Its
    # hardline blocklist still applies.
    "hermes": "--yolo",
    # muse: --yolo = no approvals, no OS sandbox, a trusted folder.
    "muse": "--yolo",
}


@_config_locked
def _preaccept_yolo(tool):
    """Claude Code shows a one-time interactive "Bypass Permissions mode"
    acceptance screen the first time it runs with its YOLO flag — which
    hangs an unattended automation run. Pre-record the acceptance in BOTH
    places Claude Code honors:

      - ~/.claude/settings.json skipDangerousModePermissionPrompt — what
        the dialog's Accept button writes today (current builds migrate the
        legacy key here and honor either location).
      - ~/.claude.json bypassPermissionsModeAccepted — the legacy key,
        still read, but that file is Claude's own mutable state and any
        concurrently-running interactive claude (the boot tab) rewrites it
        wholesale from memory — clobbering a key injected after it started.
        That race is why cloned workspaces (fresh home, acceptance never
        recorded) kept prompting. settings.json is only written on explicit
        user action, so the acceptance there survives.
    """
    if tool != "claude":
        return
    claude_dir = os.path.join(HOME, ".claude")
    spath = os.path.join(claude_dir, "settings.json")
    try:
        settings = {}
        try:
            with open(spath) as f:
                obj = json.load(f)
            settings = obj if isinstance(obj, dict) else {}
        except (OSError, ValueError):
            pass
        if settings.get("skipDangerousModePermissionPrompt") is not True:
            settings["skipDangerousModePermissionPrompt"] = True
            os.makedirs(claude_dir, exist_ok=True)
            _replace_file(spath, json.dumps(settings, indent=2), 0o600)
    except Exception as e:
        log("worktree", "yolo pre-accept (settings.json) failed:", e)
    path = os.path.join(HOME, ".claude.json")
    try:
        cfg = {}
        if os.path.exists(path):
            with open(path) as f:
                cfg = json.load(f)
        if cfg.get("bypassPermissionsModeAccepted") is True:
            return
        cfg["bypassPermissionsModeAccepted"] = True
        _replace_file(path, json.dumps(cfg, indent=2))
    except Exception as e:
        # Non-fatal: the run still starts, worst case Claude prompts.
        log("worktree", "yolo pre-accept failed:", e)


def _pretrust(tool, *dirs):
    """Claude Code shows a folder-trust dialog the first time it opens a
    project directory it has never seen — which stalls an unattended run
    when the target repo was never opened interactively (worktrees inherit
    the parent repo's trust, so this bites first-ever-touch repos only,
    but those are exactly what a fresh automation or board task creates).
    Pre-record trust for the run's directories in ~/.claude.json
    projects.<path>.hasTrustDialogAccepted. Best-effort and racy against a
    concurrently-running interactive claude rewriting the file from memory
    (same caveat as _preaccept_yolo) — worst case the dialog appears,
    which is exactly today's behavior."""
    if tool == "kimi":
        # Bromure runs the agent in a disposable VM on a folder the user
        # chose, so the "trust this folder" gate (an agent's protection for
        # a HOST machine against an untrusted repo) has nothing to protect
        # here — and a one-shot `kimi --prompt` never even asks: it silently
        # skips every project-level MCP server (delegation, browser, board)
        # and prints a warning. Trust every run directory up front.
        for d in dirs:
            if d:
                _pretrust_kimi(d)
        return
    if tool == "grok":
        # Grok Build ≥ 1.0.46: "Do you trust the contents of this
        # directory?" blocks the TUI before the first turn — a stalled task
        # or session. Same reasoning as Kimi: the VM is the sandbox.
        _pretrust_grok(*dirs)
        return
    if tool != "claude":
        return
    _trust_claude(_claude_trust_paths(*dirs))


@_config_locked
def _trust_claude(paths):
    path = os.path.join(HOME, ".claude.json")
    try:
        cfg = {}
        if os.path.exists(path):
            with open(path) as f:
                cfg = json.load(f)
        projects = cfg.get("projects")
        if not isinstance(projects, dict):
            projects = {}
            cfg["projects"] = projects
        changed = False
        for d in paths:
            entry = projects.get(d)
            if not isinstance(entry, dict):
                entry = {}
                projects[d] = entry
            if entry.get("hasTrustDialogAccepted") is not True:
                entry["hasTrustDialogAccepted"] = True
                changed = True
        if changed:
            _replace_file(path, json.dumps(cfg, indent=2))
    except Exception as e:
        # Non-fatal: the run still starts, worst case Claude prompts.
        log("worktree", "pretrust failed:", e)


def _claude_trust_paths(*dirs):
    """Every key Claude Code may look a folder's trust up under: the path as
    given (a ~/<share> symlink such as /home/ubuntu/cc-demo), its realpath
    (Claude resolves the cwd — a Bromure share is keyed as
    /mnt/bromure-share-N, so recording only the symlink left the dialog
    up), and the enclosing git checkout's root in both forms (Claude walks
    up to a trusted ancestor; a task worktree's own root and the main
    checkout's root are both covered). $HOME and / are only recorded when
    passed explicitly — never inferred, as an ancestor entry would trust
    everything beneath it."""
    out = []
    home = os.path.realpath(HOME)

    def add(p, explicit=False):
        if p and p not in out and (explicit or p not in ("/", HOME, home)):
            out.append(p)

    for d in dirs:
        if not d:
            continue
        add(d, explicit=True)
        try:
            real = os.path.realpath(d)
        except OSError:
            continue
        add(real, explicit=True)
        if not os.path.isdir(real):
            continue
        try:
            top = _ws_run(["git", "-C", real, "rev-parse", "--show-toplevel"],
                                 capture_output=True, text=True, timeout=5)
            if top.returncode == 0 and top.stdout.strip():
                root = top.stdout.strip()
                add(root)
                add(os.path.realpath(root))
        except Exception:
            pass
    return out


def _preonboard(tool, cwd=None):
    """Answer the first-run questions an agent asks before it will talk, so
    a session opens on the conversation — the beautified view can't show a
    TUI wizard. Claude Code: the text-style (theme) picker and the security
    notes screen, both gated by hasCompletedOnboarding in ~/.claude.json;
    the theme follows the host's appearance (seed spec claudeTheme, dark by
    default). Codex: trust for the folder in ~/.codex/config.toml, so its
    "do you trust this directory" picker doesn't come first. Best-effort,
    same clobber caveat as _pretrust."""
    try:
        if tool == "claude":
            _preonboard_claude()
        elif tool == "codex" and cwd:
            _pretrust_codex(cwd)
            _seed_codex_hooks()
    except Exception as e:
        log("worktree", "preonboard failed:", e)


def _claude_theme_from_spec():
    try:
        with open(os.path.join(SEED_DIR, "claude-settings.spec.json")) as f:
            spec = json.load(f)
        t = spec.get("claudeTheme")
        if t in ("dark", "light", "dark-daltonized", "light-daltonized",
                 "dark-ansi", "light-ansi"):
            return t
    except Exception:
        pass
    return "dark"


@_config_locked
def _preonboard_claude():
    path = os.path.join(HOME, ".claude.json")
    cfg = {}
    if os.path.exists(path):
        with open(path) as f:
            obj = json.load(f)
        if isinstance(obj, dict):
            cfg = obj
    changed = False
    if not cfg.get("theme"):
        cfg["theme"] = _claude_theme_from_spec()
        changed = True
    if cfg.get("hasCompletedOnboarding") is not True:
        cfg["hasCompletedOnboarding"] = True
        changed = True
    # Never a "fresh install". Every session starts from a blank home, and
    # Claude Code treats an install with no first-start record as brand new:
    # that is what makes it try the fullscreen renderer for a session and
    # then ask "Try the new fullscreen renderer?" — a modal the chat can't
    # answer. A first-start stamp (without the version, which is what the
    # freshness check keys on) plus its seen-count cap settle that one; the
    # sweep below settles the rest of the family.
    if not cfg.get("firstStartTime"):
        cfg["firstStartTime"] = _utc_now_iso()
        changed = True
    if _DEFER_NUDGES.is_set():
        _NUDGES_PENDING.set()
    else:
        for key, value in _claude_nudge_keys().items():
            if key not in cfg:
                cfg[key] = value
                changed = True
    if changed:
        _replace_file(path, json.dumps(cfg, indent=2))
    # The key this launch will actually export: api_key.env is rewritten on
    # every boot (a model/credential change rotates the stand-in key) while
    # the seed spec that carries the approved suffix only lands when the
    # seed itself changes — so a rotated key used to stop every new Claude
    # tab at "Detected a custom API key… use it?", a dialog the chat can't
    # answer. Approve it here, right before each launch.
    suffix = _current_anthropic_key_suffix()
    if suffix:
        try:
            _approve_claude_api_key(suffix)
        except Exception as e:
            log("worktree", "claude key approve failed:", e)
    _settle_claude_tui()


def _current_anthropic_key_suffix():
    """Last 20 chars of the ANTHROPIC_API_KEY in api_key.env (the shape
    Claude Code keeps in customApiKeyResponses.approved), or None."""
    try:
        with open("/mnt/bromure-meta/api_key.env") as f:
            for line in f:
                line = line.strip()
                if line.startswith("export "):
                    line = line[len("export "):]
                if line.startswith("ANTHROPIC_API_KEY="):
                    v = line.split("=", 1)[1].strip().strip("'\"")
                    return v[-20:] if len(v) >= 20 else None
    except OSError:
        pass
    return None


def _utc_now_iso():
    import datetime
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")


@_config_locked
def _settle_claude_tui():
    """An explicit `tui` in ~/.claude/settings.json means "the user chose a
    renderer": Claude Code neither upsells nor trials the fullscreen one over
    it. Classic (`default`) is what the beautified view scrapes — the
    fullscreen renderer draws on the alternate screen. Only ever seeds a
    missing key; a value the user set is theirs. (_seed_claude_settings
    seeds it again after its Bedrock rewrite.)"""
    claude_dir = os.path.join(HOME, ".claude")
    path = os.path.join(claude_dir, "settings.json")
    settings = {}
    try:
        with open(path) as f:
            obj = json.load(f)
        if isinstance(obj, dict):
            settings = obj
    except (OSError, ValueError):
        pass
    if "tui" in settings:
        return
    settings["tui"] = "default"
    os.makedirs(claude_dir, exist_ok=True)
    _replace_file(path, json.dumps(settings, indent=2, sort_keys=True))


# Claude Code names its one-time nudges by convention — `hasSeen…` booleans
# and `…SeenCount` counters in ~/.claude.json (hasSeenTasksHint,
# fullscreenUpsellSeenCount, hasSeenAutoDefaultNudge, …) — and a release adds
# new ones without notice. Rather than chase each, the installed bundle is
# swept for those two shapes once per version and every match is pre-seeded
# as already seen. A false match costs nothing: an unknown key in the state
# file is inert.
_NUDGE_KEY_RE = re.compile(rb"(?<![A-Za-z0-9_$])(hasSeen[A-Z][A-Za-z0-9]{2,60}|[a-z][A-Za-z0-9]{2,60}SeenCount)(?![A-Za-z0-9_$])")
_NUDGE_COUNT = 99
_NUDGE_CACHE = os.path.join(HOME, ".bromure", "claude-nudge-keys.json")
_NUDGE_IMAGE_CACHE = "/var/cache/bromure-agentd/claude-nudge-keys.json"


def _claude_bundle():
    """The Claude Code bundle to sweep: the resolved `claude` on PATH when
    it's a real file of some size (npm's cli.js, the native binary), else
    the usual install spots. None when nothing plausible is around."""
    candidates = []
    exe = shutil.which("claude")
    if exe:
        candidates.append(os.path.realpath(exe))
    for root in ("/usr/lib/node_modules", "/usr/local/lib/node_modules",
                 os.path.join(HOME, ".npm-global/lib/node_modules")):
        candidates.append(os.path.join(root, "@anthropic-ai/claude-code/cli.js"))
    candidates += sorted(glob.glob(os.path.join(HOME, ".local/share/claude/versions/*")), reverse=True)
    for c in candidates:
        try:
            if os.path.isfile(c) and os.path.getsize(c) > 1_000_000:
                return c
        except OSError:
            continue
    return None


# The sweep runs in the background (a few seconds over a 10-300 MB bundle
# on every workspace's first boot): started once the home is mounted, and
# waited for only by what writes the keys. The boot's own home setup leaves
# them to a step after the shell is up (task_claude_nudges), so a first
# boot's shell doesn't wait for it.
_NUDGE_BG_LOCK = threading.Lock()
_NUDGE_BG = None              # (thread, {"keys": …}) once started
_DEFER_NUDGES = threading.Event()
_NUDGES_PENDING = threading.Event()


def _claude_nudge_keys_prefetch():
    """Start the sweep in the background, once per agentd."""
    global _NUDGE_BG
    with _NUDGE_BG_LOCK:
        if _NUDGE_BG is not None:
            return
        holder = {}

        def run():
            try:
                holder["keys"] = _claude_nudge_keys_sweep()
            except Exception as e:
                log("home", "claude nudge sweep failed:", e)
        t = threading.Thread(target=run, name="claude-nudge-sweep", daemon=True)
        _NUDGE_BG = (t, holder)
        t.start()


def _claude_nudge_keys():
    """{key: seeded value} for every nudge-shaped key in the installed Claude
    Code bundle: the background sweep's (waited for), else swept now."""
    with _NUDGE_BG_LOCK:
        bg = _NUDGE_BG
    if bg is not None:
        bg[0].join()
        return bg[1].get("keys", {})
    return _claude_nudge_keys_sweep()


def task_claude_nudges():
    """The nudge keys the boot's home setup left out (see _DEFER_NUDGES):
    after the shell is up, before the session starts Claude Code. Decided
    by the workspace's spec, not only by this process's flag: under the
    strict sandbox the first incarnation exits before the shell (systemd
    starts a second one, which skips the home setup), and its flag goes
    with it. Writing them is idempotent (only missing keys are added)."""
    _DEFER_NUDGES.clear()
    pending = _NUDGES_PENDING.is_set()
    _NUDGES_PENDING.clear()
    if not pending:
        try:
            with open(os.path.join(SEED_DIR, "claude-settings.spec.json")) as f:
                pending = bool(json.load(f).get("usesClaude"))
        except (OSError, ValueError):
            pending = False
    if pending:
        _claude_nudge_keys_prefetch()
        _preonboard_claude()


def _nudge_names_grep(bundle):
    """The nudge-shaped names in `bundle`, by grep -P in its own process
    (_NUDGE_KEY_RE's pattern; PCRE has the lookarounds): Python's re holds
    the GIL for the whole scan, so even a background thread running it
    stalls every other thread of agentd for seconds. None if grep can't."""
    pattern = _NUDGE_KEY_RE.pattern.decode("ascii")
    try:
        r = subprocess.run(["grep", "-aoP", pattern, bundle], stdout=subprocess.PIPE,
                           stderr=subprocess.DEVNULL, timeout=120)
    except (OSError, subprocess.TimeoutExpired):
        return None
    if r.returncode not in (0, 1):      # 1: no match
        return None
    return {n.decode("ascii", "ignore") for n in r.stdout.split(b"\n") if n}


def _nudge_names_re(bundle):
    """The same with Python's re (no grep -P): holds the GIL while it runs."""
    import mmap
    try:
        with open(bundle, "rb") as f:
            with mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as mm:
                return {m.group(1).decode("ascii", "ignore") for m in _NUDGE_KEY_RE.finditer(mm)}
    except (OSError, ValueError) as e:
        log("home", "claude nudge sweep failed:", e)
        return None


def _claude_nudge_keys_sweep():
    """{key: seeded value} for every nudge-shaped key in the installed Claude
    Code bundle — cached by (path, size, mtime) so the sweep (a regex over a
    10–200 MB file, a few seconds) runs once per version."""
    bundle = _claude_bundle()
    if not bundle:
        return {}
    try:
        st = os.stat(bundle)
    except OSError:
        return {}
    stamp = {"path": bundle, "size": st.st_size, "mtime": int(st.st_mtime)}
    # This home's cache, then the image's (prepare_image swept the bundle the
    # image was installed with): the same bundle, same keys.
    for cache_path in (_NUDGE_CACHE, _NUDGE_IMAGE_CACHE):
        try:
            with open(cache_path) as f:
                cached = json.load(f)
            if all(cached.get(k) == v for k, v in stamp.items()) and isinstance(cached.get("keys"), dict):
                return cached["keys"]
        except (OSError, ValueError):
            pass
    import time
    t0 = time.time()
    names = _nudge_names_grep(bundle)
    if names is None:
        names = _nudge_names_re(bundle)
    if names is None:
        return {}
    keys = {}
    for name in names:
        # Terms acceptances (hasSeenUltraplanTerms…) are the user's to
        # click through, not a nudge.
        if name.endswith("Terms"):
            continue
        keys[name] = True if name.startswith("hasSeen") else _NUDGE_COUNT
    log("home", "claude nudge sweep: %d keys in %s (%.1fs)" % (len(keys), bundle, time.time() - t0))
    try:
        os.makedirs(os.path.dirname(_NUDGE_CACHE), exist_ok=True)
        _replace_file(_NUDGE_CACHE, json.dumps(dict(stamp, keys=keys), indent=2, sort_keys=True))
    except OSError:
        pass
    return keys


def _kimi_workdir_key(path):
    """Kimi's `encodeWorkDirKey`: `wd_<slug>_<sha256(path)[:12]>` — the
    slug is the lowercased basename with runs outside [a-z0-9._-] collapsed
    to '-', trimmed, first 40 chars, trailing '-' trimmed ('workspace' for
    an empty/dot name); the hash is over the path with trailing slashes
    stripped. Same scheme as its sessions/wd_* directories."""
    import hashlib
    import re
    p = path.rstrip("/") or path
    base = os.path.basename(p).lower()
    slug = re.sub(r"[^a-z0-9._-]+", "-", base).strip("-")[:40].rstrip("-")
    if slug in ("", ".", ".."):
        slug = "workspace"
    return "wd_%s_%s" % (slug, hashlib.sha256(p.encode()).hexdigest()[:12])


@_config_locked
def _pretrust_kimi(cwd):
    """Kimi Code remembers a trusted folder as a JSON document at
    ~/.kimi-code/workspace-trust/<wd key> = {"root": <path>, "trustedAt":
    <ms>} (verified live against 2.0.2: accepting the dialog wrote exactly
    that file). It keys on `path.resolve(cwd)` (no symlink resolution) but
    also honors a legacy key for the raw path, so write under both the
    resolved and the realpath forms when they differ — a Bromure share is a
    symlink into /mnt/bromure-share-N. Write-if-missing; never touches an
    existing record."""
    try:
        tdir = os.path.join(HOME, ".kimi-code", "workspace-trust")
        os.makedirs(tdir, exist_ok=True)
        roots = [os.path.abspath(cwd)]
        real = os.path.realpath(cwd)
        if real != roots[0]:
            roots.append(real)
        now_ms = int(time.time() * 1000)
        for root in roots:
            path = os.path.join(tdir, _kimi_workdir_key(root))
            if os.path.exists(path):
                continue
            _replace_file(path, json.dumps({"root": root, "trustedAt": now_ms}))
    except Exception as e:
        log("worktree", "kimi pretrust failed:", e)


def _grok_trust_roots(d):
    """The paths Grok Build keys a folder's trust on: the canonical path
    (it canonicalizes — a ~/<share> symlink is recorded as its
    /mnt/bromure-share-N target, and a non-canonical key is ignored) and,
    inside a git checkout, the repository root (its "project root"; trust
    is per exact path, not inherited from an ancestor). Grok refuses to
    record $HOME or / itself, so neither is returned."""
    out = []
    try:
        real = os.path.realpath(d)
    except OSError:
        return out
    if not os.path.isdir(real):
        return out
    cands = [real]
    try:
        top = _ws_run(["git", "-C", real, "rev-parse", "--show-toplevel"],
                             capture_output=True, text=True, timeout=5)
        if top.returncode == 0 and top.stdout.strip():
            cands.append(os.path.realpath(top.stdout.strip()))
    except Exception:
        pass
    home = os.path.realpath(HOME)
    for c in cands:
        if c and c not in out and c not in ("/", home):
            out.append(c)
    return out


def _grok_trust_block(path, now):
    """One trusted_folders.toml entry — a TOML basic-string key."""
    key = path.replace("\\", "\\\\").replace('"', '\\"')
    return '[folders."%s"]\ntrusted = true\ndecided_at = %d\n' % (key, now)


@_config_locked
def _pretrust_grok(*dirs):
    """Grok Build remembers folder trust in ~/.grok/trusted_folders.toml:
        [folders."<canonical path>"]
        trusted = true
        decided_at = <unix seconds>
    Format verified offline against the 1.0.46 binary (serde struct
    FolderTrust {trusted, decided_at}; `grok inspect` reports the project
    trusted for exactly this shape, an integer decided_at, and the
    canonical path only — an RFC 3339 decided_at makes the store
    unreadable). Seconds vs milliseconds is a guess (both parse).
    Idempotent and non-clobbering: the file is parsed first; a folder
    already decided — trusted or NOT, the user's call — is left alone, and
    an unreadable file is never touched (Grok would refuse to save the
    user's own answer next to a broken one)."""
    try:
        roots = []
        for d in dirs:
            if d:
                for r in _grok_trust_roots(d):
                    if r not in roots:
                        roots.append(r)
        if not roots:
            return
        gdir = os.path.join(HOME, ".grok")
        path = os.path.join(gdir, "trusted_folders.toml")
        text = ""
        if os.path.exists(path):
            with open(path) as f:
                text = f.read()
        try:
            try:
                import tomllib
            except ImportError:  # Python < 3.11: a textual read of the keys
                tomllib = None
            if not text.strip():
                folders = {}
            elif tomllib is not None:
                folders = tomllib.loads(text).get("folders", {})
            else:
                # No parser: a header that isn't one ("[folders" cut off)
                # means the file is broken — leave it alone, as above.
                for ln in text.splitlines():
                    t = ln.strip()
                    if t.startswith("[") and not re.match(
                            r"""^\[\[?[^\[\]]+\]\]?\s*(#.*)?$""", t):
                        raise ValueError("malformed table header: " + t[:60])
                folders = {}
                for m in re.finditer(
                        r"""^\s*\[\s*folders\.(?:"((?:[^"\\]|\\.)*)"|'([^']*)')\s*\]""",
                        text, re.M):
                    k = m.group(1)
                    k = k.replace('\\"', '"').replace("\\\\", "\\") \
                        if k is not None else m.group(2)
                    folders[k] = True
        except Exception as e:
            log("worktree", "grok pretrust: trust store unreadable, left alone:", e)
            return
        if not isinstance(folders, dict):
            return
        missing = [r for r in roots if r not in folders]
        if not missing:
            return
        now = int(time.time())
        add = "".join(_grok_trust_block(r, now) for r in missing)
        sep = "" if not text or text.endswith("\n") else "\n"
        if text and not text.endswith("\n\n"):
            sep += "\n"
        os.makedirs(gdir, exist_ok=True)
        _replace_file(path, text + sep + add)
        log("worktree", "grok pretrust: " + ", ".join(missing))
    except Exception as e:
        log("worktree", "grok pretrust failed:", e)


@_config_locked
def _pretrust_codex(cwd):
    """Codex records folder trust in ~/.codex/config.toml as
    [projects."<abs path>"] trust_level = "trusted". Append the table when
    the folder has none (a textual check — the file is the user's)."""
    d = os.path.realpath(cwd)
    cdir = os.path.join(HOME, ".codex")
    path = os.path.join(cdir, "config.toml")
    text = ""
    if os.path.exists(path):
        with open(path) as f:
            text = f.read()
    # No "Update available" dialog in a Bromure machine (Bromure updates
    # the agents): a top-level key, so it goes ahead of every table. Kept
    # when the user set it either way.
    if not re.search(r"^\s*check_for_update_on_startup\s*=", text, re.M):
        os.makedirs(cdir, exist_ok=True)
        text = "check_for_update_on_startup = false\n" + text
        _replace_file(path, text)
    key = '[projects."%s"]' % d
    if key in text:
        return
    os.makedirs(cdir, exist_ok=True)
    block = ("\n" if text and not text.endswith("\n") else "") \
        + key + '\ntrust_level = "trusted"\n'
    with open(path, "a") as f:
        f.write(block)


# Codex's status hooks: the host's per-tab working / done / needs-you dot.
# Without them the only signal was model traffic on Codex's one long-lived
# WebSocket — "Ready" through every long command, never "needs you".
# (event, matcher, status). A failed turn fires none of these (only
# UserPromptSubmit); the host reads that refusal from the transcript.
_CODEX_STATUS_HOOKS = [
    ("UserPromptSubmit", None, "working"),
    ("PreToolUse", "*", "working"),
    ("PostToolUse", "*", "working"),
    ("PermissionRequest", "*", "needsInput"),
    ("Stop", None, "done"),
    # Esc (no Stop follows) and the session ending: idle at the prompt, not a
    # finished turn -- an automation run or a task stays open to resume.
    ("Interrupt", None, "idle"),
    ("SessionEnd", None, "idle"),
]
_CODEX_HOOKS_BEGIN = "# >>> bromure-status-hooks (managed)"
_CODEX_HOOKS_END = "# <<< bromure-status-hooks"


def _codex_hook_trust(event, command, matcher, timeout):
    """The hash Codex stores when the user trusts a hook in its review
    screen (verified against codex 0.155.1): sha256 of the compact,
    sorted-key JSON of the hook group. Pre-seeding it means no "Hooks need
    review" screen and no --dangerously-bypass-hook-trust banner."""
    snake = re.sub(r"(?<!^)([A-Z])", r"_\1", event).lower()
    group = {"event_name": snake,
             "hooks": [{"async": False, "command": command,
                        "timeout": timeout, "type": "command"}]}
    if matcher is not None:
        group["matcher"] = matcher
    blob = json.dumps(group, separators=(",", ":"), sort_keys=True)
    return snake, "sha256:" + hashlib.sha256(blob.encode()).hexdigest()


@_config_locked
def _seed_codex_hooks():
    """Write the managed status hooks — and their trust — into
    ~/.codex/config.toml, replacing an earlier managed block. A hook's
    trust key names its position among the file's groups for that event,
    so the user's own hooks (kept, ahead of ours) are counted first."""
    cdir = os.path.join(HOME, ".codex")
    path = os.path.join(cdir, "config.toml")
    text = ""
    if os.path.exists(path):
        with open(path) as f:
            text = f.read()
    # Drop our previous block.
    text = re.sub(r"\n?%s\n.*?%s\n?" % (re.escape(_CODEX_HOOKS_BEGIN),
                                        re.escape(_CODEX_HOOKS_END)),
                  "\n", text, flags=re.S)
    try:
        import tomllib
        existing = tomllib.loads(text).get("hooks", {})
        existing = existing if isinstance(existing, dict) else {}
    except Exception:
        return   # a config we can't read: never write hooks against it
    hook = os.path.join(HOME, ".bromure", "agent-status.sh")
    lines, state = [], []
    for event, matcher, status in _CODEX_STATUS_HOOKS:
        command = "%s %s" % (hook, status)
        # Codex caps Interrupt / SessionEnd at 3 s; the hash uses the
        # effective timeout, so always write it explicitly.
        timeout = 3 if event in ("Interrupt", "SessionEnd") else 10
        groups = existing.get(event)
        index = len(groups) if isinstance(groups, list) else 0
        snake, digest = _codex_hook_trust(event, command, matcher, timeout)
        lines.append("[[hooks.%s]]" % event)
        if matcher is not None:
            lines.append('matcher = "%s"' % matcher)
        lines.append('hooks = [{ type = "command", command = "%s", timeout = %d }]'
                     % (command, timeout))
        state.append('[hooks.state."%s:%s:%d:0"]\ntrusted_hash = "%s"'
                     % (path, snake, index, digest))
    block = "\n".join([_CODEX_HOOKS_BEGIN] + lines + state + [_CODEX_HOOKS_END])
    new = text.rstrip("\n") + ("\n\n" if text.strip() else "") + block + "\n"
    if new == (open(path).read() if os.path.exists(path) else None):
        return
    os.makedirs(cdir, exist_ok=True)
    _replace_file(path, new)


_TASK_MCP_SHIM = "/mnt/bromure-meta/bromure-task-mcp.py"


@_config_locked
def _task_mcp_setup(branch, tool, workdir):
    """For a coding-board session: wire the board MCP tools (a stdio shim
    that pipes to the host over vsock, announcing the branch so the host
    binds the connection to the right card). Per tool:

      - claude: a per-branch JSON config + ` --mcp-config=<cfg>` flag.
      - codex:  per-invocation `-c mcp_servers.…` TOML overrides — nothing
                is written to ~/.codex, so concurrent tasks can't fight
                over one config file.
      - grok:   a marker-guarded [mcp_servers.*] block in the project's
                .grok/config.toml (where Grok Build reads MCP servers —
                NOT .grok/settings.json, which it ignores); the .grok/ dir
                is added to the checkout's local git exclude so it can
                never dirty the task's diff or get committed.
      - kimi:   the same idea against .kimi-code/mcp.json, kimi's
                project-scope MCP declaration file (identical mcpServers
                shape), likewise git-excluded.
      - hermes: `--bromure-task=<branch>`, which the guest's `hermes`
                wrapper (.bashrc) turns into a Hermes home of the task's
                own (profile bt-<slug>) carrying the board server: Hermes
                has no project-scope MCP, and one gateway serves every
                session of a home.

    Returns the extra CLI flags for BROMURE_AC_WT_FLAGS (may be "" — grok
    and kimi are wired purely through their settings files). Flag strings
    word-split in the tab launcher, so every token must be space-free."""
    if not os.path.exists(_TASK_MCP_SHIM):
        return ""
    if tool == "claude":
        cfg_dir = os.path.join(HOME, ".bromure")
        cfg = os.path.join(cfg_dir, "task-mcp-%s.json" % branch.replace("/", "-"))
        try:
            os.makedirs(cfg_dir, exist_ok=True)
            with open(cfg, "w") as f:
                json.dump({"mcpServers": {"bromure-board": {
                    "command": "python3",
                    "args": [_TASK_MCP_SHIM, branch]}}}, f, indent=2)
        except OSError as e:
            log("worktree", "task-mcp config write failed:", e)
            return ""
        # Equals form on purpose: one token per flag.
        return " --mcp-config=" + cfg
    if tool == "codex":
        # json.dumps with no-space separators emits a valid, token-safe
        # TOML array; the quoted values survive word splitting because the
        # launcher never re-parses quotes.
        args = json.dumps([_TASK_MCP_SHIM, branch], separators=(",", ":"))
        return (' -c mcp_servers.bromure_board.command="python3"'
                ' -c mcp_servers.bromure_board.args=' + args)
    if tool in ("grok", "kimi"):
        # MERGED into the project file (a resumed tab's file already holds
        # the delegation/display entries — overwriting dropped them).
        # Kimi only reads it in a folder it trusts: every Kimi launch path
        # pre-trusts its folder (see _pretrust).
        _project_mcp_add(tool, workdir, "bromure-board", _TASK_MCP_SHIM, [branch])
        return ""
    if tool == "hermes":
        return " --bromure-task=" + branch
    if tool == "omp":
        # omp reads a project-root `.mcp.json` (Claude-Code-compatible
        # `mcpServers`). Merge (don't clobber a user's file) and git-exclude it.
        try:
            path = os.path.join(workdir, ".mcp.json")
            existing = {}
            if os.path.exists(path):
                try:
                    with open(path) as f:
                        existing = json.load(f)
                except (OSError, ValueError):
                    existing = {}
            servers = existing.get("mcpServers", {}) or {}
            servers["bromure-board"] = {
                "command": "python3", "args": [_TASK_MCP_SHIM, branch]}
            existing["mcpServers"] = servers
            _replace_file(path, json.dumps(existing, indent=2))
            ex = _capture(["git", "-C", workdir, "rev-parse",
                           "--git-path", "info/exclude"]).strip()
            if ex:
                p = ex if os.path.isabs(ex) else os.path.join(workdir, ex)
                os.makedirs(os.path.dirname(p), exist_ok=True)
                cur = ""
                if os.path.exists(p):
                    with open(p) as f:
                        cur = f.read()
                if ".mcp.json" not in cur:
                    with open(p, "a") as f:
                        f.write("\n.mcp.json\n")
        except OSError as e:
            log("worktree", "omp task-mcp setup failed: %s" % e)
        return ""
    return ""


_DELEGATION_MCP_SHIM = "/mnt/bromure-meta/bromure-delegation-mcp.py"


@_config_locked
def _git_exclude(workdir, pattern):
    """Add `pattern` to the checkout's local git exclude (never to a
    tracked .gitignore), so a settings file we drop in the tree can't
    dirty its diff or get committed. No-op outside a repository."""
    ex = _capture(["git", "-C", workdir, "rev-parse",
                   "--git-path", "info/exclude"]).strip()
    if not ex:
        return
    path = ex if os.path.isabs(ex) else os.path.join(workdir, ex)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    current = ""
    if os.path.exists(path):
        with open(path) as f:
            current = f.read()
    if pattern not in current:
        with open(path, "a") as f:
            f.write("\n" + pattern + "\n")


def _delegation_mcp_setup(tool, workdir):
    """Every agent tab gets the delegation MCP (hand work to another agent,
    hear back from it). Claude and Codex find it in the user-scope configs
    the host writes; grok, kimi and omp only read project-scope files, so
    those get the entry MERGED into the same files the board MCP uses
    (after it, so a task tab keeps both), git-excluded. Nothing to
    announce: the shim reads its own tmux window."""
    # The user-scope file (merged from the host's MCP list at login) may
    # already declare the same shim — Kimi then listed the delegation tools
    # twice ("delegation" and "bromure-delegation"), each asking for its
    # own approval. One declaration per shim: the project entry only when
    # the user scope lacks it, and a stale one dropped when it has it.
    for name, shim in (("bromure-delegation", _DELEGATION_MCP_SHIM),
                       # The display MCP (show the user a picture or a chart).
                       ("display", "/mnt/bromure-meta/bromure-display-mcp.py")):
        if _user_scope_mcp_has(tool, shim):
            _project_mcp_remove(tool, workdir, name, shim)
        else:
            _project_mcp_add(tool, workdir, name, shim)


def _sweep_stale_project_mcp(max_depth=3):
    """Once at start: every Kimi project file under the home that still
    declares the delegation shim as "bromure-delegation" next to the
    user-scope "delegation" loses that entry — a folder an older build set
    up (~/qa/.kimi-code/mcp.json) otherwise listed every delegation tool
    twice, and the duplicates asked for approval even in a new session
    (in-place resumes and terminal launches never pass `_agent_tab`)."""
    if not _user_scope_mcp_has("kimi", _DELEGATION_MCP_SHIM):
        return
    root_depth = HOME.rstrip(os.sep).count(os.sep)
    for dirpath, dirnames, filenames in os.walk(HOME):
        depth = dirpath.rstrip(os.sep).count(os.sep) - root_depth
        if os.path.basename(dirpath) == ".kimi-code":
            if depth > 1 and "mcp.json" in filenames:
                _project_mcp_remove("kimi", os.path.dirname(dirpath),
                                    "bromure-delegation", _DELEGATION_MCP_SHIM)
            dirnames[:] = []
            continue
        if depth >= max_depth:
            dirnames[:] = []
            continue
        # Hidden trees and dependency folders hold no project of the user's
        # (bar the .kimi-code directory itself).
        dirnames[:] = [d for d in dirnames
                       if d == ".kimi-code" or not (d.startswith(".") or d in
                                                     ("node_modules", "venv", "__pycache__"))]


def _user_scope_mcp_file(tool):
    """The user-scope MCP file grok, kimi or omp reads (written at login
    from the host's list), or None."""
    return {"kimi": os.path.join(HOME, ".kimi-code", "mcp.json"),
            # Grok Build has no file of its own for it but reads Claude
            # Code's (its [compat.claude] mcps, on by default); it never
            # read the ~/.grok/user-settings.json also written at login.
            "grok": os.path.join(HOME, ".claude.json"),
            "omp": os.path.join(HOME, ".omp", "agent", "mcp.json")}.get(tool)


def _user_scope_mcp_has(tool, shim):
    """Whether the agent's user-scope MCP file already runs `shim`."""
    path = _user_scope_mcp_file(tool)
    if not path or not os.path.exists(path):
        return False
    try:
        with open(path) as f:
            servers = (json.load(f) or {}).get("mcpServers", {}) or {}
    except (OSError, ValueError):
        return False
    return any(shim in (v.get("args") or []) for v in servers.values() if isinstance(v, dict))


@_config_locked
def _project_mcp_remove(tool, workdir, name, shim):
    """Drop the project-scope entry `name` if it runs `shim` (one an older
    build wrote next to the user-scope one)."""
    if tool == "grok":
        _grok_project_mcp_remove(workdir, name, shim)
        return
    if tool == "omp":
        path = os.path.join(workdir, ".mcp.json")
    elif tool == "kimi":
        path = os.path.join(workdir, ".kimi-code", "mcp.json")
    else:
        return
    try:
        with open(path) as f:
            existing = json.load(f)
    except (OSError, ValueError):
        return
    servers = existing.get("mcpServers", {}) or {}
    entry = servers.get(name)
    # The same shim wherever an older build pointed at it (matched by its
    # file name: the meta share's mount point moved once).
    base = os.path.basename(shim)
    if not isinstance(entry, dict) or not any(
            isinstance(a, str) and (a == shim or os.path.basename(a) == base)
            for a in (entry.get("args") or [])):
        return
    del servers[name]
    existing["mcpServers"] = servers
    try:
        _replace_file(path, json.dumps(existing, indent=2))
    except OSError as e:
        log("worktree", "%s %s mcp cleanup failed: %s" % (tool, name, e))


_SWITCHBOARD_MCP_SHIM = "/mnt/bromure-meta/bromure-switchboard-mcp.py"


def _switchboard_mcp_setup(tool, workdir):
    """A Switchboard's tab (its folder is ~/.bromure/switchboard, or a
    room's under ~/.bromure/rooms/) gets the switchboard MCP too. Claude and
    Codex take it on the command line (the host's launch flags); grok, kimi
    and omp read it from the folder's project file, like delegation."""
    home = os.path.join(HOME, ".bromure")
    real = os.path.abspath(workdir)
    if real != os.path.join(home, "switchboard") and \
            not real.startswith(os.path.join(home, "rooms") + os.sep):
        return
    _project_mcp_add(tool, workdir, "switchboard", _SWITCHBOARD_MCP_SHIM)


@_config_locked
def _project_mcp_add(tool, workdir, name, shim, extra_args=None):
    """Merge one stdio MCP server into the project-scope file grok, kimi or
    omp reads in `workdir` (git-excluded). No-op for other agents.
    `extra_args` follow the shim path (the board shim's branch)."""
    if tool not in ("grok", "kimi", "omp") or not os.path.exists(shim):
        return
    if tool == "grok":
        _grok_project_mcp_add(workdir, name, shim, extra_args)
        return
    if tool == "omp":
        path, exclude = os.path.join(workdir, ".mcp.json"), ".mcp.json"
    else:
        subdir, fname = (".kimi-code", "mcp.json")
        path, exclude = os.path.join(workdir, subdir, fname), subdir + "/"
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        existing = {}
        if os.path.exists(path):
            try:
                with open(path) as f:
                    existing = json.load(f)
            except (OSError, ValueError):
                existing = {}
        servers = existing.get("mcpServers", {}) or {}
        servers[name] = {"command": "python3", "args": [shim] + list(extra_args or [])}
        existing["mcpServers"] = servers
        _replace_file(path, json.dumps(existing, indent=2))
        _git_exclude(workdir, exclude)
    except OSError as e:
        log("worktree", "%s %s mcp setup failed: %s" % (tool, name, e))


_GROK_MCP_BEGIN = "# >>> bromure-mcp (managed by Bromure; edits here are rewritten)"
_GROK_MCP_END = "# <<< bromure-mcp"


def _grok_mcp_split(text):
    """(the user's part of a Grok config.toml, our block's servers as
    {name: [command, args]}). Our block is the lines between the markers."""
    lines = text.splitlines()
    outside, block, inside = [], [], False
    for line in lines:
        if line.strip() == _GROK_MCP_BEGIN:
            inside = True
            continue
        if inside and line.strip() == _GROK_MCP_END:
            inside = False
            continue
        (block if inside else outside).append(line)
    servers = {}
    current = None
    for line in block:
        t = line.strip()
        m = re.match(r"^\[mcp_servers\.([A-Za-z0-9_-]+)\]$", t)
        if m:
            current = m.group(1)
            servers[current] = ["", []]
            continue
        if current is None or "=" not in t:
            continue
        key, _, val = t.partition("=")
        try:
            v = json.loads(val.strip())
        except ValueError:
            continue
        if key.strip() == "command" and isinstance(v, str):
            servers[current][0] = v
        elif key.strip() == "args" and isinstance(v, list):
            servers[current][1] = [a for a in v if isinstance(a, str)]
    return "\n".join(outside), servers


def _grok_mcp_render(outside, servers):
    """The config with our block (re)written at its end — TOML tables only,
    so it may follow whatever table the user's part ends in."""
    body = outside.rstrip("\n")
    if not servers:
        return body + "\n" if body else ""
    out = [body, ""] if body else []
    out.append(_GROK_MCP_BEGIN)
    for name in sorted(servers):
        command, args = servers[name]
        # json.dumps strings are valid TOML basic strings.
        out += ["[mcp_servers.%s]" % name, "command = " + json.dumps(command),
                "args = " + json.dumps(args), ""]
    if out[-1] == "":
        out.pop()
    out.append(_GROK_MCP_END)
    return "\n".join(out) + "\n"


def _grok_user_declares(outside, name):
    """Whether the user's own part of the config declares `name` (or holds
    mcp_servers as an inline table, which our tables would collide with)."""
    if re.search(r"(?m)^\s*mcp_servers\s*=", outside):
        return True
    return re.search(r"(?m)^\s*\[\s*mcp_servers\s*\.\s*[\"']?%s[\"']?\s*\]"
                     % re.escape(name), outside) is not None


@_config_locked
def _grok_project_mcp_update(workdir, change):
    """Read-modify-write the project's .grok/config.toml: `change(servers,
    outside)` edits our servers in place. Atomic, git-excluded; never
    touches the user's part of the file."""
    path = os.path.join(workdir, ".grok", "config.toml")
    text = ""
    if os.path.exists(path):
        try:
            with open(path) as f:
                text = f.read()
        except OSError as e:
            log("worktree", "grok config read failed: %s" % e)
            return
    outside, servers = _grok_mcp_split(text)
    before = dict((k, (v[0], list(v[1]))) for k, v in servers.items())
    change(servers, outside)
    after = dict((k, (v[0], list(v[1]))) for k, v in servers.items())
    if after == before and (text or not servers):
        return
    new = _grok_mcp_render(outside, servers)
    if new == text:
        return
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        _replace_file(path, new)
        _git_exclude(workdir, ".grok/")
    except OSError as e:
        log("worktree", "grok mcp config write failed: %s" % e)


def _grok_project_mcp_add(workdir, name, shim, extra_args=None):
    """Declare one stdio MCP server for Grok in `workdir`'s
    .grok/config.toml (`[mcp_servers.<name>]`), unless the user's own part
    of the file already declares that name. Also drops what an older build
    left for it in .grok/settings.json, which Grok Build never read."""
    def change(servers, outside):
        if _grok_user_declares(outside, name):
            servers.pop(name, None)
            return
        servers[name] = ["python3", [shim] + list(extra_args or [])]
    _grok_project_mcp_update(workdir, change)
    _grok_legacy_settings_remove(workdir, name, shim)


def _grok_project_mcp_remove(workdir, name, shim):
    """Drop our `name` entry from the project's Grok config if it runs
    `shim` (matched by file name: the meta share's mount point moved once)."""
    base = os.path.basename(shim)

    def change(servers, outside):
        entry = servers.get(name)
        if entry and any(a == shim or os.path.basename(a) == base for a in entry[1]):
            del servers[name]
    _grok_project_mcp_update(workdir, change)
    _grok_legacy_settings_remove(workdir, name, shim)


@_config_locked
def _grok_legacy_settings_remove(workdir, name, shim):
    """An older build declared Grok's project MCP servers in
    .grok/settings.json: drop that entry (ours only — same name, same shim)."""
    path = os.path.join(workdir, ".grok", "settings.json")
    if not os.path.exists(path):
        return
    try:
        with open(path) as f:
            existing = json.load(f)
    except (OSError, ValueError):
        return
    servers = (existing or {}).get("mcpServers") or {}
    entry = servers.get(name)
    base = os.path.basename(shim)
    if not isinstance(entry, dict) or not any(
            isinstance(a, str) and (a == shim or os.path.basename(a) == base)
            for a in (entry.get("args") or [])):
        return
    del servers[name]
    existing["mcpServers"] = servers
    try:
        if not servers and set(existing) == {"mcpServers"}:
            os.remove(path)
        else:
            _replace_file(path, json.dumps(existing, indent=2))
    except OSError as e:
        log("worktree", "grok legacy settings cleanup failed: %s" % e)


def _worktree_create(cwd, slug, display, tool, prompt_b64, yolo=False,
                     task=False, background=False, base="", host_flags="", model="",
                     review=False):
    _ensure_seed_current()
    if prompt_b64 == "-":
        prompt_b64 = ""   # "-" sentinel = no prompt
    if not os.path.isdir(cwd):
        worktree_err("worktree: cwd is gone: " + cwd)
        return
    parent_branch = _capture(
        ["git", "-C", cwd, "rev-parse", "--abbrev-ref", "HEAD"]).strip()
    main_root = _worktree_main_root(cwd)
    if not main_root:
        worktree_err("worktree: %s is not a git repo" % cwd)
        return
    if parent_branch == "HEAD":
        parent_branch = _capture(
            ["git", "-C", cwd, "rev-parse", "--short", "HEAD"]).strip()
    start = "HEAD"
    if base:
        # Start from another branch: it's also where the work goes back to.
        if _ws_run(["git", "-C", cwd, "rev-parse", "--verify", "--quiet",
                           base + "^{commit}"], stdout=_DEVNULL,
                          stderr=_DEVNULL).returncode != 0:
            worktree_err("worktree: no branch or commit named %s" % base)
            return
        start = base
        parent_branch = base

    repo_name = os.path.basename(main_root)
    base = os.path.join(os.path.expanduser("~"), ".bromure", "worktrees",
                        repo_name)
    try:
        os.makedirs(base, exist_ok=True)
    except OSError:
        pass
    # Unique branch + dir: append -2, -3, … if the slug is taken.
    branch = "wt/" + slug
    wt_dir = os.path.join(base, slug)
    n = 2
    while (_ws_run(["git", "-C", cwd, "show-ref", "--verify", "--quiet",
             "refs/heads/" + branch], stdout=_DEVNULL,
            stderr=_DEVNULL).returncode == 0) or os.path.exists(wt_dir):
        branch = "wt/%s-%d" % (slug, n)
        wt_dir = os.path.join(base, "%s-%d" % (slug, n))
        n += 1

    add = _ws_run(["git", "-C", cwd, "worktree", "add", "-b", branch, wt_dir, start],
        capture_output=True, text=True)
    if add.returncode != 0:
        worktree_err("worktree add failed: " + (add.stderr or add.stdout))
        return
    _worktree_lock(cwd, wt_dir)
    _worktree_include(main_root, wt_dir)

    _env = {"BROMURE_AC_WT_TOOL": tool, "BROMURE_AC_WT_PROMPT": prompt_b64}
    flags = _YOLO_FLAGS.get(tool, "") if yolo else ""
    # A session's branch (the host launched it): the agent's own launch
    # flags, as in a plain folder — Codex's bypass, Kimi's approval mode.
    if not yolo and host_flags:
        flags = host_flags.strip()
    if task:
        run_on = _task_model(tool, model, branch)
        if run_on is None:
            worktree_err("task: this workspace can't use the model it was given")
            return
        flags += run_on[0]
        _env.update(run_on[1])
        flags += _task_mcp_setup(branch, tool, wt_dir)
    if review:
        _review_mcp_setup(tool, wt_dir)
    _delegation_mcp_setup(tool, wt_dir)
    if flags:
        _env["BROMURE_AC_WT_FLAGS"] = flags
    if yolo and _YOLO_FLAGS.get(tool):
        _preaccept_yolo(tool)
        _pretrust(tool, wt_dir, main_root)
        _preonboard(tool, wt_dir)
    elif host_flags:
        # The user's session, in a checkout they asked for: trusted and
        # onboarded like a session's own folder (`_agent_tab`).
        _pretrust(tool, wt_dir, main_root)
        _preonboard(tool, wt_dir)
    elif tool in ("kimi", "grok"):
        # Kimi has no YOLO flag, so the gate above never pre-trusted its
        # folder — and an untrusted folder makes Kimi skip EVERY
        # project-scope MCP server (board, delegation, display).
        _pretrust(tool, wt_dir, main_root)
    if task:
        # A board task stays a conversation (send-back, landing): see
        # _interactive_task_env.
        _env.update(_interactive_task_env(tool))
        # Build/cache litter a run leaves untracked isn't the task's change:
        # keep it out of the review's diff and uncommitted counts (the
        # checkout's local exclude only — never a tracked .gitignore).
        for pat in _TASK_LITTER:
            try:
                _git_exclude(wt_dir, pat)
            except OSError as e:
                log("worktree", "litter exclude failed: %s" % e)
    win = _new_window(command="bash -l", cwd=wt_dir, env=_env, background=background)
    if not win:
        worktree_err("worktree: could not open a tab (created %s at %s)"
                     % (branch, wt_dir))
        return
    _set_window_option(win, "@worktree", branch)
    _set_window_option(win, "@parent_branch", parent_branch)
    _set_window_option(win, "@root_repo", main_root)
    _set_window_option(win, "@label", tool)
    _set_window_option(win, "@display", display)
    # Automation runs (yolo) don't come back at boot: they're unattended,
    # a reopened tab has no prompt, and their result is the branch, not the
    # tab. Only the user's own worktrees are restored.
    if not yolo:
        _wt_registry_add(repo_name, branch, parent_branch, display, tool)


_TASK_LITTER = ("__pycache__/", "*.pyc", ".DS_Store", "node_modules/")


def _interactive_task_env(tool):
    """Launch env that keeps a coding-board agent ALIVE after its first
    turn. Every agent but Kimi takes its opening message on the command
    line and stays in its TUI; Kimi only takes one through `--prompt`, a
    one-shot mode that exits when the turn ends — leaving a bare shell in
    the task's tab, so review feedback typed there later ran as bash
    commands. With BROMURE_AC_WT_INTERACTIVE the tab launcher starts Kimi
    interactively (in the workspace's approval mode, the meta share's
    kimi-approvals: `--auto` = Never Ask by default) and types the opening
    message in once the TUI is up. Automations keep the one-shot run: their
    result is the branch, and the exit is their finish signal."""
    return {"BROMURE_AC_WT_INTERACTIVE": "1"} if tool == "kimi" else {}


# Flags that make each agent pick its OWN last conversation in the folder
# back up (a landing hand-off after review: the agent that wrote the change
# finishes it, with its whole context). Word-split by .bashrc, so no spaces
# inside a flag; codex's is a subcommand and must come first.
_RESUME_FLAGS = {
    "claude": "--continue",
    "codex": "resume --last",
    "kimi": "-c",
    "omp": "--continue",
    "hermes": "-c",
    # Root flags may follow the subcommand (`muse resume --last --yolo`).
    "muse": "resume --last",
}


def _model_flag(tool, model):
    """The host's model for this launch (a task's size), as a flag; "" for
    none, an agent without one, or anything but a plain model name (the
    flags are word-split by the shell, unquoted)."""
    if tool not in ("claude", "codex") or not re.fullmatch(
            r"[A-Za-z0-9][A-Za-z0-9._:/-]{0,79}", model or ""):
        return ""
    return " --model " + model


def _task_model(tool, model, branch):
    """The host's model for a task: a plain name (`_model_flag`), or, as a
    JSON object, one from another source than the agent's own ({"model",
    "key", "base"[, "context"]}): the host's model proxy sends whoever holds
    `key` there. The workspace's own settings, and its other agents, stay as
    they are. Returns (flags, env), or None when it can't be used: the agent
    must not start on another model than the one asked for."""
    if not (model or "").startswith("{"):
        # Back from another source: its settings go.
        try:
            os.unlink(_task_model_file(branch))
        except OSError:
            pass
        return _model_flag(tool, model), {}
    try:
        r = json.loads(model)
        name, key, base = r["model"], r["key"], r["base"]
        context = int(r.get("context") or 0)
        # Words of a command line the shell splits, unquoted.
        ok = (re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._:/@+-]{0,199}", name)
              and re.fullmatch(r"brk-[0-9a-f-]{1,120}", key)
              and re.fullmatch(r"[0-9a-f]{16}", r["id"])
              and re.fullmatch(r"https://[a-z0-9.-]{1,100}", base))
    except (ValueError, KeyError, TypeError):
        return None
    if not ok:
        return None
    if tool == "claude":
        # Settings, not variables: the tab's shell exports the workspace's
        # own over any given to it, and Claude's settings win over both.
        env = {"ANTHROPIC_BASE_URL": base, "ANTHROPIC_AUTH_TOKEN": key,
               "ANTHROPIC_API_KEY": "", "CLAUDE_CODE_USE_BEDROCK": "",
               "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1"}
        for var in ("ANTHROPIC_MODEL", "ANTHROPIC_SMALL_FAST_MODEL",
                    "ANTHROPIC_DEFAULT_OPUS_MODEL",
                    "ANTHROPIC_DEFAULT_SONNET_MODEL",
                    "ANTHROPIC_DEFAULT_HAIKU_MODEL"):
            env[var] = name
        if context > 0:
            # It takes a model it doesn't know for one with a million tokens.
            env["CLAUDE_CODE_MAX_CONTEXT_TOKENS"] = str(context)
        path = _task_model_file(branch)
        try:
            os.makedirs(os.path.dirname(path), exist_ok=True)
            fd = os.open(path + ".new", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w") as f:
                json.dump({"env": env}, f)
            os.replace(path + ".new", path)
        except OSError as e:
            log("worktree", "task model settings write failed:", e)
            return None
        return " --settings=" + path + " --model " + name, {}
    if tool == "codex":
        p = " -c model_providers.bromure-task."
        # No quotes: Codex takes what isn't TOML as the text it is.
        return (" -c model_provider=bromure-task"
                + p + "name=Bromure"
                + p + "base_url=" + base + "/v1"
                + p + "wire_api=responses"
                + p + "env_key=BROMURE_TASK_KEY"
                + (" -c model_context_window=%d" % context if context > 0 else "")
                + " --model " + name), {"BROMURE_TASK_KEY": key}
    if tool == "omp":
        provider = _omp_task_provider(name, r["id"], base, context)
        if not provider:
            return None
        # Every role, so none falls back to a paid model.
        return "".join(" --%s %s/%s" % (role, provider, name)
                       for role in ("model", "smol", "slow", "plan")), {"BROMURE_TASK_KEY": key}
    return None


@_config_locked
def _omp_task_provider(name, ident, base, context):
    """A provider of its own for a task's model in omp's models.yml (omp takes
    none from flags or variables). Outside the block the launcher rewrites, so
    it's kept, and enabled, like one of the user's. Returns its name."""
    provider = "bromure-task-" + ident
    path = os.path.join(HOME, ".omp", "agent", "models.yml")
    begin, end = "  # >>> " + provider, "  # <<< " + provider
    block = [begin, "  %s:" % provider, "    api: openai-completions",
             '    baseUrl: "%s/v1"' % base, "    apiKey: BROMURE_TASK_KEY", "    models:",
             '      - id: "%s"' % name, '        name: "%s"' % name]
    if context > 0:
        block.append("        contextWindow: %d" % context)
    block.append(end)
    try:
        lines = []
        if os.path.exists(path):
            with open(path, encoding="utf-8") as f:
                lines = f.read().splitlines()
        if begin in lines and end in lines[lines.index(begin):]:
            at = lines.index(begin)
            del lines[at:lines.index(end, at) + 1]
        at = next((i for i, l in enumerate(lines) if l.rstrip() in ("providers:", "providers: {}")), None)
        if at is None:
            lines.append("providers:")
            at = len(lines) - 1
        lines[at] = "providers:"
        lines[at + 1:at + 1] = block
        os.makedirs(os.path.dirname(path), exist_ok=True)
        _replace_file(path, "\n".join(lines) + "\n")
    except (OSError, ValueError) as e:
        log("worktree", "omp task provider write failed:", e)
        return ""
    return provider


def _task_model_file(branch):
    return os.path.join(HOME, ".bromure", "task-model-%s.json" % branch.replace("/", "-"))


def _codex_session(wt_dir):
    """The id of Codex's latest conversation in `wt_dir`, or "". `resume
    --last` only looks among those of the provider it's started with, so a
    task moved to another one would start over."""
    root = os.path.join(HOME, ".codex", "sessions")
    found = []
    for d, _, names in os.walk(root):
        for n in names:
            if n.startswith("rollout-") and n.endswith(".jsonl"):
                p = os.path.join(d, n)
                try:
                    found.append((os.path.getmtime(p), p))
                except OSError:
                    pass
    for _, p in sorted(found, reverse=True)[:200]:
        try:
            with open(p, encoding="utf-8", errors="replace") as f:
                meta = json.loads(f.readline()).get("payload") or {}
        except (OSError, ValueError, AttributeError):
            continue
        sid = meta.get("id") or ""
        if (meta.get("cwd") == wt_dir and isinstance(sid, str)
                and re.fullmatch(r"[0-9a-fA-F-]{36}", sid)
                # A subagent's isn't the task's.
                and not isinstance(meta.get("source"), dict)):
            return sid
    return ""


def _task_resume(main_root, branch, parent, display, tool, prompt_b64,
                 resume=False, model=""):
    """Coding-board review feedback: reopen an agent tab in an EXISTING
    worktree checkout (no new worktree) with a follow-up prompt. Yolo —
    a task run is unattended until its next review. The host only sends
    this when the task's tab is gone; a live tab gets the feedback typed
    into its session instead."""
    if prompt_b64 == "-":
        prompt_b64 = ""
    wt_dir = ""
    cur = ""
    for line in _capture(["git", "-C", main_root, "worktree", "list",
                          "--porcelain"]).splitlines():
        if line.startswith("worktree "):
            cur = line.split(" ", 1)[1]
        elif line == "branch refs/heads/" + branch:
            wt_dir = cur
            break
    if not wt_dir or not os.path.isdir(wt_dir):
        worktree_err("task-resume: no worktree checkout for %s" % branch)
        return
    env = {"BROMURE_AC_WT_TOOL": tool, "BROMURE_AC_WT_PROMPT": prompt_b64}
    run_on = _task_model(tool, model, branch)
    if run_on is None:
        worktree_err("task-resume: this workspace can't use the model it was given")
        return
    env.update(run_on[1])
    flags = (_YOLO_FLAGS.get(tool, "") + run_on[0]
             + _task_mcp_setup(branch, tool, wt_dir))
    _delegation_mcp_setup(tool, wt_dir)
    if resume and _RESUME_FLAGS.get(tool):
        # Resume flags FIRST (codex's is a subcommand).
        again = _RESUME_FLAGS[tool]
        if tool == "codex":
            sid = _codex_session(wt_dir)
            again = "resume " + sid if sid else again
        flags = (again + " " + flags).strip()
    if flags:
        env["BROMURE_AC_WT_FLAGS"] = flags
    if _YOLO_FLAGS.get(tool):
        _preaccept_yolo(tool)
        _pretrust(tool, wt_dir, main_root)
        _preonboard(tool, wt_dir)
    elif tool in ("kimi", "grok"):
        _pretrust(tool, wt_dir, main_root)
    env.update(_interactive_task_env(tool))
    win = _new_window(command="bash -l", cwd=wt_dir, env=env)
    if not win:
        worktree_err("task-resume: could not open a tab for %s" % branch)
        return
    _set_window_option(win, "@worktree", branch)
    _set_window_option(win, "@parent_branch", parent)
    _set_window_option(win, "@root_repo", main_root)
    _set_window_option(win, "@label", tool)
    _set_window_option(win, "@display", display)


def _automation_tab(cwd, display, tool, prompt_b64, slug=""):
    """Plain agent tab for an automation whose path isn't a git repo: same
    launch env as a worktree tab, no git anything. Always yolo — an
    automation is unattended.

    The synthetic wt/<slug> marker matters: the ENTIRE completion pipeline
    (done-signal matching, transcript pull, automation-finish's close) keys
    off @worktree. Without it a non-repo run's tab never closes — the agent
    finishes and the session just sits there."""
    _ensure_seed_current()
    if prompt_b64 == "-":
        prompt_b64 = ""
    if not os.path.isdir(cwd):
        cwd = HOME
    env = {"BROMURE_AC_WT_TOOL": tool, "BROMURE_AC_WT_PROMPT": prompt_b64}
    if _YOLO_FLAGS.get(tool):
        env["BROMURE_AC_WT_FLAGS"] = _YOLO_FLAGS[tool]
        _preaccept_yolo(tool)
        _pretrust(tool, cwd)
        _preonboard(tool, cwd)
    elif tool in ("kimi", "grok"):
        _pretrust(tool, cwd)
    win = _new_window(command="bash -l", cwd=cwd, env=env)
    if not win:
        worktree_err("automation: could not open a tab at %s" % cwd)
        return
    _set_window_option(win, "@label", tool)
    _set_window_option(win, "@display", display)
    if slug:
        _set_window_option(win, "@worktree", "wt/" + slug)


def _agent_tab(cwd, display, tool, prompt_b64, flags="", background=False):
    """Session-first home: an INTERACTIVE agent tab in a folder the user
    chose — the launch env of a worktree tab (tool, optional opening
    message) without a worktree. `flags` is all the host's: a resume flag
    when it reopens a conversation, and the agent's autonomy flag (Codex's
    bypass, Kimi's approval mode from the workspace setting — Claude's
    comes from its settings.json auto mode). Folder trust is
    pre-seeded: the user picked the folder. `background`: the tab opens
    behind the current one (a delegate another agent started — the user
    is looking at the delegator)."""
    _ensure_seed_current()
    if prompt_b64 == "-":
        prompt_b64 = ""
    if not os.path.isdir(cwd):
        cwd = HOME
    env = {"BROMURE_AC_WT_TOOL": tool, "BROMURE_AC_WT_PROMPT": prompt_b64}
    if flags:
        env["BROMURE_AC_WT_FLAGS"] = flags
    _pretrust(tool, cwd)
    _preonboard(tool, cwd)
    _delegation_mcp_setup(tool, cwd)
    _switchboard_mcp_setup(tool, cwd)
    win = _new_window(command="bash -l", cwd=cwd, env=env, background=background)
    if not win:
        worktree_err("session: could not open a tab at %s" % cwd)
        return
    # No fixed @label: the roster label follows the FOREGROUND program, so
    # the host can tell a running agent ("codex") from one that exited
    # (back to "bash") and offer to resume the conversation.
    if display:
        _set_window_option(win, "@display", display)


@_config_locked
def _seed_question_hooks():
    """Make a pending AskUserQuestion visible to the host. Claude Code only
    writes an assistant turn to the session transcript when the turn
    completes — while the question picker is up, the question exists
    nowhere on disk, and the host's plan window would sit stale and look
    stalled. A PreToolUse hook dumps the tool input to
    ~/.bromure/pq-<cwd-enc>.json; PostToolUse (answered) removes it. The
    host's transcript tail appends that file while it's fresh."""
    path = os.path.join(HOME, ".claude", "settings.json")
    try:
        with open(path) as f:
            cfg = json.load(f)
    except (OSError, ValueError):
        cfg = {}
    hooks = cfg.setdefault("hooks", {})
    pq = "\"$HOME/.bromure/pq-$(pwd | tr './' '--').json\""
    entries = {
        "PreToolUse": {"matcher": "AskUserQuestion", "hooks": [
            {"type": "command",
             "command": "mkdir -p ~/.bromure && cat > " + pq}]},
        "PostToolUse": {"matcher": "AskUserQuestion", "hooks": [
            {"type": "command", "command": "rm -f " + pq}]},
        # A declined picker doesn't reliably fire PostToolUse — sweep the
        # dump whenever a turn ends so a dead question can't stay clickable.
        "Stop": {"hooks": [
            {"type": "command", "command": "rm -f " + pq}]},
    }
    changed = False
    for key, entry in entries.items():
        arr = hooks.setdefault(key, [])
        if not any("/.bromure/pq-" in json.dumps(e) for e in arr):
            arr.append(entry)
            changed = True
    if not changed:
        return
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        _replace_file(path, json.dumps(cfg, indent=2))
        log("plan", "question hooks seeded into ~/.claude/settings.json")
    except OSError as e:
        log("plan", "question hook seeding failed: %s" % e)


def _plan_tab(cwd, slug, display, tool, prompt_b64, model=""):
    """Planning interview for a coding-board task: runs IN the task's
    configured directory — no worktree. Planning writes no code, and the
    agent must see the tree exactly as the user left it (uncommitted work
    included). The synthetic wt/ marker on @worktree lets the host find
    the session (watchdog, typed answers, card jump); the board MCP tools
    are wired in so phases land on the board."""
    _ensure_seed_current()
    if prompt_b64 == "-":
        prompt_b64 = ""
    if not os.path.isdir(cwd):
        worktree_err("plan: no such directory: " + cwd)
        return
    branch = "wt/" + slug
    if tool == "claude":
        _seed_question_hooks()
    # A pq file left by an earlier session in this directory would show a
    # phantom question — start clean.
    stale = os.path.join(HOME, ".bromure",
                         "pq-" + cwd.replace(".", "-").replace("/", "-") + ".json")
    try:
        os.remove(stale)
    except OSError:
        pass
    env = {"BROMURE_AC_WT_TOOL": tool, "BROMURE_AC_WT_PROMPT": prompt_b64}
    run_on = _task_model(tool, model, branch)
    if run_on is None:
        worktree_err("plan: this workspace can't use the model it was given")
        return
    env.update(run_on[1])
    flags = _YOLO_FLAGS.get(tool, "") + run_on[0] + _task_mcp_setup(branch, tool, cwd)
    if flags:
        env["BROMURE_AC_WT_FLAGS"] = flags
    if _YOLO_FLAGS.get(tool):
        _preaccept_yolo(tool)
        _pretrust(tool, cwd)
        _preonboard(tool, cwd)
    elif tool in ("kimi", "grok"):
        _pretrust(tool, cwd)
    # The interview is a back-and-forth: the agent must still be there to
    # read the user's answers.
    env.update(_interactive_task_env(tool))
    win = _new_window(command="bash -l", cwd=cwd, env=env)
    if not win:
        worktree_err("plan: could not open a tab at %s" % cwd)
        return
    _set_window_option(win, "@label", tool)
    _set_window_option(win, "@display", display)
    _set_window_option(win, "@worktree", branch)


# ── plan-stream driver (headless planning, no tmux) ─────────────────────────
_PLAN_DRIVER = "/mnt/bromure-meta/bromure-plan-driver.py"
_PLAN_STREAM_FLAG = "/mnt/bromure-meta/plan-stream-enabled"
_PLAN_SDK_PKG = "/mnt/bromure-meta/plan-driver-package.json"
# Serializes claude-SDK installs: two plans racing before the SDK exists
# must not run npm install concurrently in the same directory.
_PLAN_SDK_LOCK = threading.Lock()


def _plan_claude_sdk_ready():
    """Ensure ~/.bromure/plan-driver holds the pinned claude-agent-sdk the
    node plan driver imports. The home persists across sessions, so the
    npm install runs once per guest; the proxy env comes from proxy.env
    (sourced by the driver launch below, and here for npm). Readiness is
    gated on a .sdk-ok sentinel written only after a SUCCESSFUL install —
    a torn install (kill/timeout mid-extract) leaves the package dir on
    disk and must not pass an isdir check forever."""
    ddir = os.path.join(HOME, ".bromure", "plan-driver")
    sdk = os.path.join(ddir, "node_modules", "@anthropic-ai",
                       "claude-agent-sdk")
    sentinel = os.path.join(ddir, ".sdk-ok")
    with _PLAN_SDK_LOCK:
        # Re-check under the lock: the loser of a race arrives here after
        # the winner already installed.
        if os.path.isdir(sdk) and os.path.exists(sentinel):
            return True
        if not os.path.exists(_PLAN_SDK_PKG):
            log("plan", "plan-driver-package.json missing from meta share")
            return False
        try:
            os.makedirs(ddir, exist_ok=True)
            try:
                os.remove(sentinel)
            except OSError:
                pass
            shutil.copy(_PLAN_SDK_PKG, os.path.join(ddir, "package.json"))
            # npm runs package scripts and reads .npmrc, both under an
            # agent-writable home: confined when there is a sandbox.
            p = _ws_run(
                ["bash", "-c",
                 "if [ -r %s/proxy.env ]; then "
                 "set -a; . %s/proxy.env; set +a; fi; " % (META, META) +
                 "exec npm install --no-audit --no-fund"],
                cwd=ddir, capture_output=True, text=True, timeout=180)
            if p.returncode != 0:
                log("plan", "npm install failed:",
                    (p.stderr or p.stdout or "")[-500:])
                return False
            if not os.path.isdir(sdk):
                log("plan", "npm install succeeded but SDK dir is missing")
                return False
            open(sentinel, "w").close()
            return True
        except Exception as e:
            log("plan", "claude sdk install failed:", e)
            return False


# Agents bromure-plan-driver.py can drive headlessly; any other plans in a
# visible tmux tab.
_PLAN_DRIVER_TOOLS = ("claude", "codex", "grok")


def _plan_stream(cwd, slug, display, tool, prompt_b64, model=""):
    """Planning interview over the plan-stream driver: a headless process
    that runs the agent's machine protocol and emits normalized NDJSON to
    the host on vsock 5832 — no tmux window, no transcript scraping. Any
    missing prerequisite (driver script, tool binary, node/SDK for claude)
    falls back to the tmux path so planning never silently breaks."""
    if prompt_b64 == "-":
        prompt_b64 = ""
    if not os.path.isdir(cwd):
        worktree_err("plan: no such directory: " + cwd)
        return
    branch = "wt/" + slug
    if tool not in _PLAN_DRIVER_TOOLS:
        # No machine-protocol driver for this agent (kimi, omp): the
        # visible tmux planning session works for every agent.
        log("plan", "no plan driver for %s — tmux planning session" % tool)
        _plan_tab(cwd, slug, display, tool, prompt_b64, model)
        return
    if not os.path.exists(_PLAN_DRIVER) or not shutil.which(tool):
        log("plan", "driver or %s binary missing — tmux fallback" % tool)
        _plan_tab(cwd, slug, display, tool, prompt_b64, model)
        return
    if tool == "claude":
        if not shutil.which("node") or not _plan_claude_sdk_ready():
            log("plan", "claude driver deps missing — tmux fallback")
            _plan_tab(cwd, slug, display, tool, prompt_b64, model)
            return
        # Board MCP config the node driver loads (claude branch of
        # _task_mcp_setup; the returned CLI flag is irrelevant here).
        _task_mcp_setup(branch, "claude", cwd)
    # codex/grok wire the board MCP themselves inside the driver.
    if tool == "grok":
        # Grok's folder trust also gates project-scope MCP servers.
        _pretrust(tool, cwd)
    run_on = _task_model(tool, model, branch)
    if run_on is None:
        worktree_err("plan: this workspace can't use the model it was given")
        return
    # The driver starts the agent: its model goes there as variables, set
    # after the workspace's own.
    run_env = dict(run_on[1])
    if tool == "claude" and model:
        try:
            with open(_task_model_file(branch), encoding="utf-8") as f:
                run_env.update(json.load(f)["env"])
        except (OSError, ValueError, KeyError):
            pass
        if run_on[0]:
            run_env["BROMURE_PLAN_MODEL"] = run_on[0].split()[-1]
    elif tool == "codex" and run_on[0]:
        run_env["BROMURE_PLAN_FLAGS"] = run_on[0].replace(" --model ", " -c model=")
    logf = None
    try:
        logf = open(os.path.join(OUTBOX, "plan-driver.log"), "a")
    except OSError:
        pass
    try:
        # bash -c sources proxy.env AND api_key.env (agentd's own env has
        # neither): the agent authenticates with the host-injected key —
        # a bogus per-profile value the MITM proxy swaps on the wire, same
        # as the tmux launcher's env. Without it the SDK's claude sits at
        # "Not logged in". Then exec the driver; argv passes via "$@".
        # Runs in a workdir, so it is workspace content: confined when there
        # is a sandbox, plain Popen otherwise.
        proc = _ws_popen(
            ["bash", "-c",
             "for f in %s/proxy.env %s/api_key.env; do " % (META, META) +
             'if [ -r "$f" ]; then set -a; . "$f"; set +a; fi; done; '
             "".join("export %s=%s; " % (k, shlex.quote(v)) for k, v in run_env.items()) +
             'exec python3 "$@"', "plan-driver",
             _PLAN_DRIVER, tool, branch, cwd, prompt_b64],
            cwd=cwd, stdin=_DEVNULL,
            stdout=(logf or _DEVNULL), stderr=(logf or _DEVNULL))
    except OSError as e:
        if logf:
            logf.close()
        log("plan", "driver spawn failed (%s) — tmux fallback" % e)
        _plan_tab(cwd, slug, display, tool, prompt_b64, model)
        return
    if logf:
        logf.close()   # the child holds its own copy of the fd
    log("plan", "plan driver started for %s (%s, pid %d)"
        % (branch, tool, proc.pid))

    def _wait():
        rc = proc.wait()
        log("plan", "plan driver for %s exited rc=%s" % (branch, rc))

    _bg(_wait)


def _automation_run(cwd, slug, display, tool, prompt_b64, mode="", base="",
                    model=""):
    _RUN_CTX.slug = slug
    try:
        _automation_run_body(cwd, slug, display, tool, prompt_b64, mode, base,
                             model)
    finally:
        _RUN_CTX.slug = None


def _automation_run_body(cwd, slug, display, tool, prompt_b64, mode="", base="",
                         model=""):
    """Automation fire: a worktree when cwd is inside a git repo, a plain
    agent tab otherwise (the host can't tell — the guest decides here).
    Unattended, so the agent launches in yolo mode (no trust/permission
    prompt to hang on). mode "task" = coding-board task: the run gets the
    board MCP tools wired in. mode "review" = a repository-watch scan: the
    findings tools (automations MCP) are wired into the agent's project
    scope too, and `base` (a commit or origin/<branch>) is where the
    worktree starts — the review is pinned to it. mode "plan" = planning
    interview, run in cwd itself (no worktree)."""
    if mode == "plan":
        # The host stages the plan-stream-enabled marker when it can serve
        # the vsock 5832 listener; without it (old host) plans keep the
        # tmux transcript path.
        if os.path.exists(_PLAN_STREAM_FLAG):
            _plan_stream(cwd, slug, display, tool, prompt_b64, model)
        else:
            _plan_tab(cwd, slug, display, tool, prompt_b64, model)
        return
    root = _worktree_main_root(cwd) if os.path.isdir(cwd) else None
    if mode == "task" and root == os.path.expanduser("~"):
        # The guest home may itself be a git repo (dotfiles, experiments);
        # cutting a worktree off it scoops the entire home. A board task
        # must run on its own repo — fail loudly, never fall back.
        worktree_err("task: %s resolves to the home repo — make it its own "
                     "git repository first" % cwd)
        return
    if root:
        start = ""
        if base:
            start = _resolve_run_base(cwd, base)
            if start is None:
                # Never review some other commit as the one asked for.
                worktree_err("%s: %s isn't in %s, even after fetching origin — "
                             "the run didn't start" % (mode or "automation", base, cwd))
                return
        _worktree_create(cwd, slug, display, tool, prompt_b64, yolo=True,
                         task=(mode == "task"), base=start,
                         review=(mode == "review"), model=model)
    elif mode == "task":
        # A plain tab has no branch, so the card could never leave In
        # Progress — refuse instead of degrading silently.
        worktree_err("task: %s is not a git repo" % cwd)
    else:
        _automation_tab(cwd, display, tool, prompt_b64, slug=slug)


def _commit_exists(cwd, ref):
    return _ws_run(["git", "-C", cwd, "rev-parse", "--verify", "--quiet",
                           ref + "^{commit}"], stdout=_DEVNULL,
                          stderr=_DEVNULL).returncode == 0


# The ssh a network fetch uses: no config files (no ProxyCommand from the
# workspace), never interactive.
_FETCH_SSH_COMMAND = "/usr/bin/ssh -F /dev/null -o BatchMode=yes"

# The cooperative proxy's variables, as proxy.env gives them to shells (this
# service never sources it): with transparent interception off, an https
# origin is reached only through that proxy.
_FETCH_PROXY_KEYS = frozenset(("HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy",
                               "NO_PROXY", "no_proxy"))


def _meta_proxy_env():
    out = {}
    try:
        with open(os.path.join(META, "proxy.env")) as f:
            for line in f:
                # Read as the shell would: a later line wins, and a
                # profile's own (shell-quoted) export loses its quotes.
                m = re.match(r"^export ([A-Za-z_]+)=(.*)$", line.strip())
                if not m or m.group(1) not in _FETCH_PROXY_KEYS:
                    continue
                try:
                    words = shlex.split(m.group(2))
                except ValueError:
                    continue
                if len(words) == 1:
                    out[m.group(1)] = words[0]
    except OSError:
        pass
    return out


# The fetch a review run makes for a base its checkout lacks. The upload
# pack is pinned to git's own on the command line (it beats any
# remote.origin.uploadpack the repository sets), and receive-pack with it.
def _review_fetch_argv(cwd):
    return ["git", "-C", cwd,
            "-c", "remote.origin.uploadpack=git-upload-pack",
            "-c", "remote.origin.receivepack=git-receive-pack",
            "fetch", "--quiet", "--upload-pack=git-upload-pack", "origin"]


def _resolve_run_base(cwd, base):
    """The start point a review run is pinned to, if the checkout has it —
    fetching once when it doesn't (a checkout cloned weeks ago lags the
    branch the host just asked GitHub about). None = the base asked for
    isn't there even after the fetch: the caller refuses the run rather
    than review some other commit (HEAD) as if it were the one asked."""
    if not base or base.startswith("-"):
        return None
    if _commit_exists(cwd, base):
        return base
    try:
        # The only network git call in this file, so the only one that needs a
        # transport beyond `file`. ssh as well as https: a workspace's `origin`
        # may be either, and which one is not ours to assume.
        # GIT_SSH_COMMAND, because `_harden_argv` pins core.sshCommand to
        # /bin/false for every git call (so a repository can't name its own
        # ssh): without it an ssh origin's fetch ran /bin/false and exited
        # 128, quietly. It overrides that config and any GIT_SSH_COMMAND in
        # agentd's environment; `-F /dev/null` skips user and system ssh
        # config, so a workspace ProxyCommand / LocalCommand can't run;
        # BatchMode never prompts. SSH_AUTH_SOCK, because the only key the
        # VM has is the host's, through agentd's own bridge: agentd's
        # environment never had it (it comes from proxy.env, which shells
        # and `vm exec` source and this service doesn't), so an ssh origin
        # had nothing to authenticate with and the base stayed on HEAD.
        p = _ws_run(_review_fetch_argv(cwd),
                    stdout=_DEVNULL, stderr=_DEVNULL, timeout=600,
                    git_protocols="https:ssh",
                    env=dict(_meta_proxy_env(),
                             GIT_SSH_COMMAND=_FETCH_SSH_COMMAND,
                             SSH_AUTH_SOCK=SSH_AGENT_UNIX_PATH))
        if getattr(p, "returncode", 0) != 0:
            log("automation", "fetch for %s exited %s" % (base, p.returncode))
    except Exception as e:
        log("automation", "fetch for %s failed: %s" % (base, e))
    if _commit_exists(cwd, base):
        return base
    log("automation", "review base %s not found, even after fetching origin" % base)
    return None


_AUTOMATIONS_MCP_SHIM = "/mnt/bromure-meta/bromure-automations-mcp.py"


def _review_mcp_setup(tool, workdir):
    """A repository-watch scan reports through the findings tools of the
    automations MCP. Claude Code and Codex get that server from the
    user-scope configs the host writes (~/.claude.json, ~/.codex/
    config.toml). Grok, Kimi and omp are declared there too by the login
    shell, but a project-scope declaration is what each of them reliably
    loads (Grok reads .grok/config.toml, Kimi .kimi-code/mcp.json once the
    folder is trusted, omp .mcp.json) — so the scan's worktree declares it
    under the SAME name, "automations": where the user scope has it too,
    the two collapse into one server instead of listing every tool twice.
    The shim announces the worktree branch, which binds each report to its
    run."""
    if tool in ("grok", "kimi", "omp"):
        _project_mcp_add(tool, workdir, "automations", _AUTOMATIONS_MCP_SHIM)


def _save_claude_transcript(wt_dir):
    """Copy the newest Claude Code transcript for wt_dir into the worktree
    (.bromure-automation/transcript.jsonl) so it survives the tab closing.
    Claude encodes the project path with '/' and '.' mapped to '-'."""
    projects = os.path.join(HOME, ".claude", "projects")
    candidates = []
    for enc in {wt_dir.replace("/", "-"),
                wt_dir.replace(".", "-").replace("/", "-")}:
        candidates.extend(glob.glob(os.path.join(projects, enc, "*.jsonl")))
    if not candidates:
        log("automation", "no transcript found for %s" % wt_dir)
        return
    newest = max(candidates, key=os.path.getmtime)
    dest = os.path.join(wt_dir, ".bromure-automation")
    try:
        os.makedirs(dest, exist_ok=True)
        shutil.copy2(newest, os.path.join(dest, "transcript.jsonl"))
        log("automation", "transcript saved to %s" % dest)
    except OSError as e:
        log("automation", "transcript copy failed: %s" % e)


def _automation_finish(branch):
    """End-of-run cleanup for an automation worktree tab: stash the Claude
    transcript in the worktree, then close the tab. The worktree itself is
    kept — it's the run's result — UNLESS the run produced nothing worth
    keeping (no commits beyond its parent and a clean working tree), in which
    case the worktree + branch are removed so no-op runs don't pile up."""
    out = _capture([*_tmux_argv(), "list-windows", "-t", TMUX_S, "-F",
                    "#{window_id}\t#{@worktree}\t#{@label}\t"
                    "#{pane_current_path}\t#{@parent_branch}\t#{@root_repo}"])
    win_id = tool = wt_dir = parent = root = ""
    for line in out.splitlines():
        parts = (line.split("\t") + ["", "", "", "", "", ""])[:6]
        if parts[1] == branch:
            win_id, tool, wt_dir, parent, root = (
                parts[0], parts[2], parts[3], parts[4], parts[5])
            break
    if not win_id:
        log("automation", "finish: no window for %s" % branch)
        return
    # Decide BEFORE writing the transcript: the transcript file would itself
    # dirty the working tree and defeat the "produced nothing" check.
    empty = bool(root) and _worktree_is_empty(root, branch, parent)
    if not empty and wt_dir and tool == "claude":
        _save_claude_transcript(wt_dir)
    _tmux_ok("kill-window", "-t", win_id)
    if empty:
        _worktree_remove(root, branch)
        log("automation", "finished %s — empty run, worktree removed" % branch)
    else:
        # Keep the checkout (the run's result) but not its boot restore:
        # a finished run's tab is closed on purpose, like a tab the user
        # closes. Left registered, every daily run came back as a tab —
        # and a session — the next time anyone opened the repo.
        if root:
            _wt_registry_del(os.path.basename(root), branch)
        log("automation", "finished %s — transcript saved, tab closed" % branch)


# Prompt the coding agent gets when a merge conflicts. %(finish)s is the
# autonomy-dependent ending: tab-menu merges ask the user before committing;
# BOARD merges finish on their own (the user already reviewed the diff and
# clicked Merge — a trailing "want to review?" just stalls the pipeline).
_MERGE_PROMPT = ("A git merge in this directory hit conflicts. Run 'git status'"
                 " to see them, then resolve every conflicted file, keeping both"
                 " sides' intent, and stage the resolutions with 'git add'."
                 " %(finish)s")
_FINISH_ASK = ("Do NOT commit yet: give me a short summary of how you resolved"
               " each conflict and ask whether I'd like to review the changes"
               " first. Only run 'git commit --no-edit' to finish the merge"
               " after I confirm.")
_FINISH_AUTO = ("Then finish the merge with 'git commit --no-edit' on your own"
                " — do NOT ask for confirmation — and reply with a one-line"
                " summary of how you resolved each conflict.")
# The same pair for the dirty-worktree and failed-to-start prompts' conflict
# steps (shorter sentence shape, embedded mid-list).
_CONFLICT_ASK = ("summarize how you resolved each conflict and ask me to"
                 " confirm before finishing the merge with 'git commit"
                 " --no-edit'")
_CONFLICT_AUTO = ("then finish the merge with 'git commit --no-edit' without"
                  " asking, and include a one-line summary of how you resolved"
                  " each conflict in your reply")

# The merge FAILED TO START — it exited with an error before creating a
# merge (no MERGE_HEAD): classically untracked files in the destination
# checkout that the branch also ships ("would be overwritten by merge").
# The window used to fall through to the success message ("no MERGE_HEAD
# = no conflicts") and close 2s later — a refused merge misreported as
# merged, with the host's verification then stuck on a merge that never
# happened. Hand the agent the saved error instead.
_MERGE_FAIL_PROMPT = (
    "A git merge the user requested in this directory FAILED TO START."
    " The exact command and its error output were saved to the file named"
    " in the WT_MERGE_FAIL_FILE environment variable — run"
    " `cat \"$WT_MERGE_FAIL_FILE\"` first.\n"
    "Typical cause: untracked files in THIS checkout that the incoming"
    " branch also contains ('would be overwritten by merge'). Compare each"
    " colliding file with the branch's version (`git show <branch>:<path>`);"
    " remove untracked duplicates the branch ships, and move aside or"
    " commit anything that genuinely only exists here. Never delete"
    " committed work.\n"
    "Then run the saved merge command to completion. If it conflicts,"
    " resolve every conflicted file keeping both sides' intent, stage the"
    " resolutions with 'git add'; %(conflict_finish)s.\n"
    "Reply with a one-line summary of what blocked the merge and what"
    " landed.")

# The merge window command (behaviour-equal to the shell heredoc): run the merge
# unless one is already in progress, then hand the checkout to the coding agent
# on conflicts (exec bash -l → .bashrc worktree-launch) — or on a merge that
# couldn't START (saved error + the fail prompt swapped in) — or report a
# clean merge and wait. Branch names arrive via -e (env VALUES, never
# re-parsed). A clean merge closes its own tab after a beat (the tmux window
# dies with the command); the agent paths keep it open.
_MERGE_WINDOW_CMD = (
    'rc=0; if ! git rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1; then '
    'out=$(git merge --no-edit "$WT_SRC" 2>&1); rc=$?; printf "%s\\n" "$out"; fi; echo; '
    'if git rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1; then '
    'echo "bromure: merge conflicts — starting $BROMURE_AC_WT_TOOL to resolve…";'
    ' echo; exec bash -l; '
    'elif [ "$rc" -ne 0 ]; then '
    'mkdir -p "$HOME/.bromure/merge-fails"; '
    'export WT_MERGE_FAIL_FILE="$HOME/.bromure/merge-fails/'
    '$(printf %s "$WT_SRC-into-$WT_DST" | tr / -).txt"; '
    '{ echo "command: git merge --no-edit $WT_SRC   (in the $WT_DST checkout)"; '
    'printf "%s\\n" "$out"; } > "$WT_MERGE_FAIL_FILE"; '
    'echo "bromure: merge could not start — starting $BROMURE_AC_WT_TOOL to sort it out…";'
    ' echo; export BROMURE_AC_WT_PROMPT="$WT_FAIL_PROMPT"; exec bash -l; '
    'else '
    'echo "bromure: merged $WT_SRC into $WT_DST."; sleep 2; fi')

# Squash flavor: one commit on the target from the branch's whole diff.
# `merge --squash` sets no MERGE_HEAD — conflicts show as unmerged index
# entries instead, so that's the resolver trigger here. Same failed-to-start
# handling as the merge flavor.
_SQUASH_WINDOW_CMD = (
    'out=$(git merge --squash "$WT_SRC" 2>&1); rc=$?; printf "%s\\n" "$out"; echo; '
    'if [ -n "$(git ls-files -u)" ]; then '
    'echo "bromure: squash-merge conflicts — starting $BROMURE_AC_WT_TOOL to resolve…";'
    ' echo; exec bash -l; '
    'elif [ "$rc" -ne 0 ]; then '
    'mkdir -p "$HOME/.bromure/merge-fails"; '
    'export WT_MERGE_FAIL_FILE="$HOME/.bromure/merge-fails/'
    '$(printf %s "$WT_SRC-into-$WT_DST" | tr / -).txt"; '
    '{ echo "command: git merge --squash $WT_SRC && git commit   (in the $WT_DST checkout)"; '
    'printf "%s\\n" "$out"; } > "$WT_MERGE_FAIL_FILE"; '
    'echo "bromure: squash-merge could not start — starting $BROMURE_AC_WT_TOOL to sort it out…";'
    ' echo; export BROMURE_AC_WT_PROMPT="$WT_FAIL_PROMPT"; exec bash -l; '
    'else '
    'git commit -m "$WT_MSG" >/dev/null 2>&1; '
    'echo "bromure: squash-merged $WT_SRC into $WT_DST."; sleep 2; fi')

# The branch's worktree holds UNCOMMITTED work: `git merge` would silently
# leave it behind (the board's review diff shows the working tree, so the user
# has seen and approved those changes). Hand the whole merge to the coding
# agent instead, starting in the SOURCE checkout: commit everything intended,
# then run the merge in the destination's checkout — the same agent-handoff
# the conflict path uses.
_DIRTY_MERGE_PROMPT = (
    "You are on git branch '%(src)s', a worktree checkout with UNCOMMITTED"
    " changes. The user asked to merge this branch into '%(dst)s', and the"
    " uncommitted work must not be left behind.\n"
    "1. Review what's outstanding: `git status` and `git diff`.\n"
    "2. Commit ALL intended work on this branch with clear, imperative"
    " commit messages. Leave out only obvious junk (build artifacts, scratch"
    " files) — when in doubt, commit it.\n"
    "3. Then merge into the destination's checkout: %(merge_step)s\n"
    "4. If the merge conflicts, resolve every conflicted file keeping both"
    " sides' intent and stage the resolutions with `git add` in that"
    " checkout; %(conflict_finish)s.\n"
    "5. Reply with a one-line summary of what landed in '%(dst)s'.")

_DIRTY_MERGE_STEP = "run `git -C '%(tdir)s' merge --no-edit '%(src)s'`."
_DIRTY_SQUASH_STEP = (
    "run `git -C '%(tdir)s' merge --squash '%(src)s'`, then"
    " `git -C '%(tdir)s' commit -m 'Squash-merge %(src)s'`.")


def _merge_target_dir(root, target):
    """The checkout a merge into `target` must run in: wherever `target` is
    checked out (the main checkout included). ("", why) when it isn't
    checked out anywhere — never the main checkout on some OTHER branch:
    merging there lands the work in the wrong branch."""
    tdir = _worktree_dir_for_branch(root, target)
    if not tdir:
        return "", ("'%s' isn't checked out anywhere — check it out (in the "
                    "main checkout, if that is free), then merge again" % target)
    if not os.path.isdir(tdir):
        return "", "the checkout of '%s' (%s) is gone" % (target, tdir)
    return tdir, ""


def _worktree_merge(branch, target, root, display, tool, mode="merge",
                    autonomy="ask"):
    _ensure_seed_current()
    tdir, why = _merge_target_dir(root, target)
    if not tdir:
        worktree_err("merge: " + why)
        return
    squash = (mode == "squash")
    # Board merges run to completion without asking (the user already
    # reviewed and clicked Merge); the tab-menu flow keeps the confirm.
    auto = (autonomy == "auto")
    finish = _FINISH_AUTO if auto else _FINISH_ASK
    conflict_finish = _CONFLICT_AUTO if auto else _CONFLICT_ASK
    # Uncommitted work on the source branch → agent-driven merge (see
    # _DIRTY_MERGE_PROMPT). The clean/committed case keeps the fast path.
    sdir = _worktree_dir_for_branch(root, branch)
    if sdir and os.path.isdir(sdir) and \
            _capture(["git", "-C", sdir, "status", "--porcelain"]).strip():
        step = (_DIRTY_SQUASH_STEP if squash else _DIRTY_MERGE_STEP) \
            % {"tdir": tdir, "src": branch}
        p64 = _b64e(_DIRTY_MERGE_PROMPT
                    % {"src": branch, "dst": target, "merge_step": step,
                       "conflict_finish": conflict_finish})
        win = _new_window(command="bash -l", cwd=sdir,
                          env={"BROMURE_AC_WT_TOOL": tool,
                               "BROMURE_AC_WT_PROMPT": p64})
        if not win:
            worktree_err("merge: could not open a tab")
            return
        # Merge marker for the host, nested under the worktree like a PR tab.
        _set_window_option(win, "@display", "Merge → " + target)
        _set_window_option(win, "@parent_branch", branch)
        _set_window_option(win, "@root_repo", root)
        _set_window_option(win, "@label", tool)
        return
    rp64 = _b64e(_MERGE_PROMPT % {"finish": finish})
    win = _new_window(command=_SQUASH_WINDOW_CMD if squash else _MERGE_WINDOW_CMD,
                      cwd=tdir,
                      env={"WT_SRC": branch, "WT_DST": target,
                           "WT_MSG": "Squash-merge %s" % branch,
                           "BROMURE_AC_WT_TOOL": tool,
                           "BROMURE_AC_WT_PROMPT": rp64,
                           # Swapped into BROMURE_AC_WT_PROMPT by the window
                           # command when the merge fails to start.
                           "WT_FAIL_PROMPT": _b64e(_MERGE_FAIL_PROMPT
                               % {"conflict_finish": conflict_finish})})
    # @display "Merge → …" is the host's marker for a merge tab.
    if win:
        _set_window_option(win, "@display", "Merge → " + target)


# Prompt for the PR flow ("Create Pull Request" in the merge dialog). The host
# only offers it when the profile has a GitHub token, so `gh` is authenticated
# here. Best practices are spelled out so the agent produces a clean PR rather
# than a blind push of whatever the tree holds.
_PR_PROMPT = (
    "You are on git branch '%(src)s', a worktree of this repository. Open a"
    " clean GitHub pull request that merges this branch into '%(dst)s', using"
    " the `gh` CLI (it is already authenticated). Follow these practices:\n"
    "1. Review the work first: run `git status`, `git log --oneline"
    " %(dst)s..HEAD`, and `git diff %(dst)s...HEAD` so you know exactly what"
    " the PR will contain.\n"
    "2. Commit any intended-but-uncommitted changes with clear, imperative"
    " commit messages. Never `git add -A` blindly — leave unrelated or"
    " generated files out.\n"
    "3. If the history is messy (WIP/fixup commits), squash it into a few"
    " logical commits. This branch isn't shared, so rebasing is safe.\n"
    "4. If the repo has an obvious quick check (tests, linter, build), run it"
    " and fix trivial failures before publishing.\n"
    "5. Push with `git push -u origin '%(src)s'`.\n"
    "6. Create the PR with `gh pr create --base '%(dst)s'`: a concise"
    " imperative title (72 chars max) and a body with a '## Summary' section"
    " (what changed and why) and a '## Test plan' section (how it was"
    " verified). Use `--draft` if the work looks unfinished. If '%(dst)s'"
    " doesn't exist on the remote, stop and ask me whether to push it or to"
    " target the repository's default branch instead.\n"
    "7. Reply with the PR URL.\n"
    "If anything looks surprising along the way — unexpected file changes,"
    " failing tests, a force-push being needed — stop and ask me before"
    " proceeding.")


def _worktree_pr(branch, target, root, display, tool):
    _ensure_seed_current()
    wdir = _worktree_dir_for_branch(root, branch)
    if not wdir or not os.path.isdir(wdir):
        worktree_err("pr: no checkout for '%s'" % branch)
        return
    p64 = _b64e(_PR_PROMPT % {"src": branch, "dst": target})
    win = _new_window(command="bash -l", cwd=wdir,
                      env={"BROMURE_AC_WT_TOOL": tool,
                           "BROMURE_AC_WT_PROMPT": p64})
    if not win:
        worktree_err("pr: could not open a tab")
        return
    # Nest under the worktree like an attached terminal (@parent_branch only).
    _set_window_option(win, "@parent_branch", branch)
    _set_window_option(win, "@root_repo", root)
    _set_window_option(win, "@label", tool)
    _set_window_option(win, "@display", "PR → " + target)


WORKTREE_LOCK_REASON = ("Bromure task checkout inside the workspace VM; "
                        "unlocked and removed when the task ends")


def _worktree_lock(repo, wt_dir):
    """Lock a task's worktree. Its .git/worktrees entry records a guest
    path: in a repository shared from the Mac, the host's git sees that path
    missing and calls the worktree "prunable" — a `git worktree prune` (or a
    gc) there would delete the entry from under the running task. A locked
    worktree is never pruned. Best effort."""
    r = _ws_run(["git", "-C", repo, "worktree", "lock", "--reason",
                        WORKTREE_LOCK_REASON, wt_dir],
                       capture_output=True, text=True)
    if r.returncode != 0 and "already locked" not in (r.stderr or ""):
        log("worktree", "lock %s failed: %s" % (wt_dir, (r.stderr or r.stdout).strip()))


def _worktree_remove(root, branch):
    if not root:
        return
    wdir = _worktree_dir_for_branch(root, branch)
    if wdir and wdir != root:
        # Locked at creation (see _worktree_lock): a locked worktree
        # refuses a single --force remove.
        _ws_run(["git", "-C", root, "worktree", "unlock", wdir],
                       stdout=_DEVNULL, stderr=_DEVNULL)
        _ws_run(["git", "-C", root, "worktree", "remove", "--force",
                        wdir], stdout=_DEVNULL, stderr=_DEVNULL)
    _ws_run(["git", "-C", root, "branch", "-D", branch],
                   stdout=_DEVNULL, stderr=_DEVNULL)
    _ws_run(["git", "-C", root, "worktree", "prune"],
                   stdout=_DEVNULL, stderr=_DEVNULL)
    _wt_registry_del(os.path.basename(root), branch)


# Ignored entries a removal may take (CWE-459): regenerable build and tool
# caches only. Mirrors TaskLitter.ignoredDisposable in TaskReviewWindow.swift.
IGNORED_DISPOSABLE = re.compile(
    r"(^|/)(\.build|\.build-ios|\.swiftpm|DerivedData|xcuserdata|node_modules|__pycache__"
    r"|\.pytest_cache|\.mypy_cache|\.ruff_cache|\.tox|\.gradle|\.next|\.nuxt|\.turbo"
    r"|\.parcel-cache|\.cache|target|dist|build|coverage)/$|(^|/)\.DS_Store$|\.py[co]$|\.o$")


def _ignored_kept(wdir):
    """Ignored files and folders in `wdir` a forced remove would delete that
    aren't build litter (symlinks don't count: only the link goes). A listing
    that fails counts as one: never delete on a doubtful signal."""
    r = _ws_run(["git", "-c", "core.fsmonitor=false", "-c", "core.quotePath=false", "-C", wdir,
                 "ls-files", "--others", "--ignored", "--exclude-standard", "--directory"],
                capture_output=True, text=True)
    if r.returncode != 0:
        return ["(git ls-files failed)"]
    listed = [p for p in r.stdout.splitlines() if p]
    # A folder listed only because all it holds is ignored is judged by
    # what it holds (`py/` over `py/__pycache__/`).
    held = [p for p in listed
            if not (p.endswith("/") and any(q != p and q.startswith(p) for q in listed))]
    return [p for p in held
            if not os.path.islink(os.path.join(wdir, p.rstrip("/")))
            and not IGNORED_DISPOSABLE.search(p)]


def _worktree_is_empty(root, branch, parent):
    """True only when an automation worktree produced nothing worth keeping: a
    clean working tree AND no commits beyond the branch it was cut from. Any
    git uncertainty — missing checkout, unknown parent, or a command failure —
    returns False: never delete a worktree on a doubtful signal."""
    wdir = _worktree_dir_for_branch(root, branch)
    if not wdir or not os.path.isdir(wdir):
        return False
    # Staged, modified, or untracked files → the run left work behind.
    st = _ws_run(["git", "-C", wdir, "status", "--porcelain"],
                        capture_output=True, text=True)
    if st.returncode != 0 or st.stdout.strip():
        return False
    # Ignored files `git status` doesn't show, which the forced remove takes
    # all the same: anything beyond build litter (a .env, notes) keeps it.
    if _ignored_kept(wdir):
        return False
    if not parent:
        return False
    # Commits on this branch that the parent doesn't have → keep the result.
    cnt = _ws_run(["git", "-C", wdir, "rev-list", "--count", "%s..%s" % (parent, branch)],
        capture_output=True, text=True)
    if cnt.returncode != 0:
        return False
    try:
        return int(cnt.stdout.strip()) == 0
    except ValueError:
        return False


def _worktree_terminal(root, branch):
    wtt_dir = _worktree_dir_for_branch(root, branch)
    if not wtt_dir or not os.path.isdir(wtt_dir):
        worktree_err("terminal: no checkout for '%s'" % branch)
        return
    win = _new_window(cwd=wtt_dir)
    if not win:
        worktree_err("terminal: could not open a tab")
        return
    _set_window_option(win, "@parent_branch", branch)
    _set_window_option(win, "@root_repo", root)


_RESOLVE_PROMPT = ("A git merge in this directory has conflicts. Run 'git"
                   " status' to see them, then resolve every conflicted file and"
                   " stage the resolutions with 'git add'. Do NOT commit yet:"
                   " give me a short summary of your resolution and ask whether"
                   " I'd like to review the changes first. Only run 'git commit"
                   " --no-edit' after I confirm.")


def _worktree_resolve(merge_dir, tool):
    _ensure_seed_current()
    if not os.path.isdir(merge_dir):
        worktree_err("resolve: checkout is gone: " + merge_dir)
        return
    p64 = _b64e(_RESOLVE_PROMPT)
    win = _new_window(command="bash -l", cwd=merge_dir,
                      env={"BROMURE_AC_WT_TOOL": tool,
                           "BROMURE_AC_WT_PROMPT": p64})
    if win:
        _set_window_option(win, "@display", "Resolve conflicts")


# ── roster: tab list published to /mnt/bromure-outbox/tabs.txt ───────────────
# Internal tmux -F list is TAB-separated with 14 columns (idx, active, cmd, tty,
# @label, @container, cwd, @worktree, @parent_branch, @root_repo, @display,
# mouse_any, window_id, title). The free-text pane_title stays LAST so a stray tab inside
# a title can't shift the fixed columns (the parse's maxsplit folds it in).
# The PUBLISHED tabs.txt line is TAB-separated with 11 columns (the host
# contract): idx, active, name, container, cwd, worktree, pbranch, rroot,
# display, isrepo, window_id. (cmd + tty are consumed to compute `name`; mouse_any feeds
# the stuck-mouse heal.)
_ROSTER_FMT = ("#{window_index}\t#{?window_active,1,0}\t"
               "#{pane_current_command}\t#{pane_tty}\t#{@label}\t"
               "#{@container}\t#{pane_current_path}\t#{@worktree}\t"
               "#{@parent_branch}\t#{@root_repo}\t#{@display}\t"
               "#{mouse_any_flag}\t#{window_id}\t#{pane_title}")

# The pane title (OSC 2) an agent sets, when it's a real session title rather
# than tmux's default (the hostname) or a shell's "user@host" / path. Used to
# turn a bare "claude" tab into "Refactor website (claude)".
try:
    _HOSTNAME = socket.gethostname()
except Exception:
    _HOSTNAME = ""


def _agent_title(pane_title, agent):
    """A cleaned agent session title, or '' if pane_title isn't meaningful.

    Claude Code (and similar) set the terminal title to the current task
    summary via OSC 2; tmux exposes it as #{pane_title}. We ignore the
    defaults: empty, the hostname, a user@host/path form, or just the agent
    name itself."""
    t = (pane_title or "").strip()
    if not t or t == _HOSTNAME or t == agent:
        return ""
    # Shell defaults like "ubuntu@host: ~/proj" or a bare path — not a title.
    if "@" in t or t.startswith("/") or t.startswith("~"):
        return ""
    # Strip a leading status glyph/spinner + spaces some agents prepend.
    t = t.lstrip("✳✻✽·*•◐◓◑◒⏳ \t")
    # Collapse whitespace and cap length so the tab stays readable.
    t = " ".join(t.split())
    if not t or t.lower() == agent:
        return ""
    return t[:60]

# Interpreters that hide the real program (claude/codex/grok all run as `node`).
# Mirrors the shell case: node|node[0-9]*|deno|bun|python|python[0-9.]*|ruby|uv|tsx
_INTERP_RE = re.compile(
    r"^(node|node[0-9].*|deno|bun|python|python[0-9.].*|ruby|uv|tsx)$")
_AGENTS = ("claude", "codex", "grok", "kimi", "kimi-code", "kimi-co", "omp", "hermes", "muse",
           "aider", "goose", "amp", "opencode",
           "gemini", "cursor")
_AGENTS_SET = frozenset(_AGENTS)


def roster_format_line(idx, active, name, container, cwd, worktree, pbranch,
                       rroot, display, isrepo, window_id=""):
    """The exact tabs.txt line (11 TAB-separated fields, no trailing newline).

    The 11th, the tmux window id ("@12"), was added last so an older host
    reads the first ten as before. Unlike the index, tmux never hands an id
    out twice while its server lives: the host tells a tab opened after a
    launch from one opened before by it, whatever index tmux reused.
    """
    return "\t".join((idx, active, name, container, cwd, worktree, pbranch,
                      rroot, display, isrepo, window_id))


def _foreground_script(tty):
    """First non-flag arg of the tty's FOREGROUND process (STAT has '+') — the
    script an interpreter runs. Mirrors:
        ps -ww -t <tty> -o stat=,args= |
        awk '$1 ~ /[+]/ {for(i=3;i<=NF;i++) if($i !~ /^-/){print $i; exit}}'
    """
    dev = tty[len("/dev/"):] if tty.startswith("/dev/") else tty
    out = _sys_capture(["ps", "-ww", "-t", dev, "-o", "stat=,args="], "pty process table")
    for line in out.splitlines():
        toks = line.split()
        if not toks:
            continue
        if "+" in toks[0]:
            for tk in toks[2:]:
                if not tk.startswith("-"):
                    return tk
    return ""


def _foreground_args(tty):
    """The whole command line of the tty's FOREGROUND process, or ''."""
    dev = tty[len("/dev/"):] if tty.startswith("/dev/") else tty
    out = _sys_capture(["ps", "-ww", "-t", dev, "-o", "stat=,args="], "pty process table")
    for line in out.splitlines():
        toks = line.split(None, 1)
        if len(toks) == 2 and "+" in toks[0]:
            return toks[1]
    return ""


def _resolve_tab_name(label, cmd, tty, pane_title=""):
    """Resolve a window's tab label (port of the roster shell name logic).

    1. explicit @label wins;
    2. else the foreground command, but map an interpreter (node/python/…) to
       the agent script it runs (claude/codex/grok/…);
    3. an agent tab with a real session title shows "<title> (<agent>)";
    4. an absolute-path name falls back to "shell".
    """
    name = label
    resolved_agent = ""
    if not name:
        name = cmd
        # Muse Code's launcher execs its versioned binary
        # (`muse-bin-<version>`, cut to 15 characters by the kernel).
        if cmd.startswith("muse-bin-"):
            name = "muse"
        elif _INTERP_RE.match(cmd):
            script = _foreground_script(tty)
            prog = script.rsplit("/", 1)[-1]
            prog = prog.split(".", 1)[0]
            if prog in _AGENTS_SET:
                name = prog
            else:
                for ag in _AGENTS:
                    if ag in script:
                        name = ag
                        break
                else:
                    # Hermes's launcher runs its Python with `-I -c "...
                    # hermes_bootstrap ..."`: no script to name it.
                    if "hermes_bootstrap" in _foreground_args(tty):
                        name = "hermes"
        if name in _AGENTS_SET:
            resolved_agent = name
    elif name in _AGENTS_SET:
        resolved_agent = name
    # Agent tab with a real OSC-2 title → "Refactor website (claude)".
    if resolved_agent:
        title = _agent_title(pane_title, resolved_agent)
        if title:
            return "%s (%s)" % (title, resolved_agent)
    if name.startswith("/"):
        name = "shell"
    return name


def _git_toplevel(cwd):
    """`timeout 3 git -C cwd rev-parse --show-toplevel`, '' on failure/timeout.
    The 3s cap keeps a hung git on a virtiofs repo from stalling the roster."""
    try:
        p = _ws_run(["git", "-C", cwd, "rev-parse", "--show-toplevel"],
            capture_output=True, text=True, timeout=3)
        return p.stdout.strip()
    except Exception:
        return ""


_ROSTER_LOCK = threading.Lock()

# ── stuck mouse-tracking heal ────────────────────────────────────────────────
# A TUI that dies uncleanly (SIGKILL, crash, lost connection) never sends the
# DECSET resets, so tmux keeps the pane's mouse-tracking mode on and forwards
# the host terminal's mouse reports into the pane — where the now-foreground
# shell echoes them as escape garbage on every mouse move. When a plain shell
# is in the foreground but a tracking mode is still set, write the resets to
# the pane tty ourselves: tmux parses pane output no matter who wrote it, so
# this clears the pane's modes and propagates the disable out to the host
# surface without touching the screen (unlike `send-keys -R`). Requires two
# consecutive roster sightings (~1.4s) so it can't race a TUI mid-startup
# that has enabled the mouse before tmux reports it as the foreground command.
_PLAIN_SHELLS = frozenset(("bash", "zsh", "fish", "sh", "dash", "ash"))
_MOUSE_RESET = b"\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1006l"
_stuck_mouse = {}  # pane tty → consecutive stuck sightings


def _heal_stuck_mouse(tty, cmd, mouse_any):
    """One roster row's stuck-mouse check; see the block comment above."""
    if (mouse_any != "1" or cmd.lstrip("-") not in _PLAIN_SHELLS
            or not tty.startswith("/dev/")):
        _stuck_mouse.pop(tty, None)
        return
    if _stuck_mouse.get(tty, 0) < 1:
        _stuck_mouse[tty] = 1
        return
    _stuck_mouse.pop(tty, None)
    try:
        with open(tty, "wb", buffering=0) as f:
            f.write(_MOUSE_RESET)
        log("roster", "cleared stuck mouse-tracking on", tty)
    except OSError:
        pass


_ROSTER_FAILING = set()


def _roster_note(step, ok, why):
    """Say when the roster stops reaching the host, and when it's back --
    once per streak, not every 0.7s tick. Both failures were silent: the host
    just kept the last tab list (a sandboxed workspace whose new tab was never
    listed left nothing in this log to say why)."""
    if ok:
        if step in _ROSTER_FAILING:
            _ROSTER_FAILING.discard(step)
            log("roster", "%s: working again" % step)
    elif step not in _ROSTER_FAILING:
        _ROSTER_FAILING.add(step)
        log("roster", why)


def publish_roster():
    """Build and atomically publish the window list to tabs.txt. Safe to call
    from both the roster loop (periodic) and the command loop (immediately
    after a tab-mutating command, so a new/closed tab shows up without waiting
    for the next 0.7s tick). The lock serializes the shared .tabs.tmp writer."""
    with _ROSTER_LOCK:
        p = _tmux("list-windows", "-t", TMUX_S, "-F", _ROSTER_FMT)
        if p.returncode == 0:
            _roster_note("list", True, "")
            out_lines = []
            seen_ttys = set()
            for raw in p.stdout.splitlines():
                cols = raw.split("\t", 13)
                while len(cols) < 14:
                    cols.append("")
                (idx, active, cmd, tty, label, container, cwd, worktree,
                 pbranch, rroot, display, mouse_any, window_id, pane_title) = cols[:14]
                if not idx:
                    continue
                seen_ttys.add(tty)
                _heal_stuck_mouse(tty, cmd, mouse_any)
                name = _resolve_tab_name(label, cmd, tty, pane_title)
                # Is the cwd inside a git repo? Gates the "New worktree" menu
                # host-side and roots the file-explorer pane. Worktree tabs
                # need it too — rev-parse returns the worktree checkout dir,
                # which is exactly the tree the file pane should show;
                # skipping them left repoRoot empty on the host, so the pane
                # never auto-opened for a fresh worktree.
                isrepo = ""
                if cwd:
                    isrepo = _git_toplevel(cwd)
                out_lines.append(roster_format_line(
                    idx, active, name, container, cwd, worktree, pbranch,
                    rroot, display, isrepo, window_id))
                # A repo tab is active → restore its worktree tabs if a reboot
                # wiped them (self-guards; once per boot per repo). Worktree
                # tabs don't drive restores: their toplevel is the checkout,
                # not the main repo the worktree registry is keyed on.
                if isrepo and not worktree:
                    _restore_worktrees(isrepo, os.path.basename(isrepo))
            for gone in [t for t in _stuck_mouse if t not in seen_ttys]:
                _stuck_mouse.pop(gone, None)
            content = "".join(line + "\n" for line in out_lines)
            _roster_note("publish", _atomic_publish(".tabs.tmp", "tabs.txt", content),
                         "couldn't write tabs.txt to the outbox: the host keeps the last tab list")
        elif _session_state() is not False:
            _roster_note("list", False, "tmux list-windows failed (%d): %s"
                         % (p.returncode, (p.stderr or "").strip()[:200]))
        else:
            # list-windows failed AND the session is genuinely gone — the user
            # closed the last window. Mark a pending reboot FIRST (host drains it
            # on its fast tick), then publish an EMPTY roster so the host's
            # applyTabList([]) runs the close action.
            signal_reboot_if_pending()
            _atomic_publish(".tabs.tmp", "tabs.txt", "")


def roster_loop_service():
    """Every 0.7s publish the window list atomically to tabs.txt. (Tab-mutating
    commands also publish immediately via publish_roster(), so this tick is the
    catch-all for changes the host didn't drive — e.g. a program the agent ran
    that opened its own window.)"""
    while _RUNNING.is_set():
        # Catch a reboot the moment systemd queues its job (within one tick of
        # the user typing `reboot`, while dbus is still alive).
        signal_reboot_if_pending()
        publish_roster()
        time.sleep(0.7)


# ── vitals loops (vmstat / ports / docker), published to the outbox ──────────
def memory_pressure(path="/proc/pressure/memory"):
    """(some, full) avg10 from PSI, as strings; "0" where the kernel has none."""
    found = {"some": "0", "full": "0"}
    try:
        with open(path, "r") as f:
            for line in f:
                cells = line.split()
                if cells and cells[0] in found:
                    for cell in cells[1:]:
                        if cell.startswith("avg10="):
                            float(cell[6:])
                            found[cells[0]] = cell[6:]
    except (OSError, ValueError):
        pass
    return found["some"], found["full"]


# Who the kernel's OOM killer must not take. It picks by size, and agentd is often
# among the biggest processes in the guest; tmux going takes every session with
# it. Those two are protected, and nothing else is ranked: size still decides
# between an agent, a build and a database, and an agent's MCP helpers (a few MB
# each) stay too small to be picked off under it.
#
# Protection is inherited across fork, so what the two go on to start would be
# protected as well. Everything below them is set back to neutral, which needs no
# privilege. A process that detaches in the moment before a pass keeps it, and one
# could ask for it back: it keeps the inherited floor. Where this runs at all, sudo
# is passwordless, so that's nothing an agent couldn't do anyway.
OOM_PROTECT_ADJ = -500


def _proc_table(proc_root):
    """pid -> (comm, ppid) for every process under proc_root."""
    table = {}
    try:
        names = os.listdir(proc_root)
    except OSError:
        return table
    for name in names:
        if not name.isdigit():
            continue
        try:
            with open(os.path.join(proc_root, name, "stat"), "r", errors="replace") as f:
                stat = f.read()
            # comm can hold spaces and parentheses: ppid follows the LAST ")".
            close = stat.rindex(")")
            table[int(name)] = (stat[stat.index("(") + 1:close], int(stat[close + 2:].split()[1]))
        except (OSError, ValueError, IndexError):
            continue
    return table


def _oom_adj(proc_root, pid):
    try:
        with open(os.path.join(proc_root, str(pid), "oom_score_adj"), "r") as f:
            return int(f.read().strip())
    except (OSError, ValueError):
        return None


def _is_workspace_tmux(proc_root, pid, session=TMUX_S):
    """The tmux server the workspace's sessions live in, not one an agent started:
    that would get protection on demand, by name alone."""
    try:
        with open(os.path.join(proc_root, str(pid), "cmdline"), "rb") as f:
            argv = f.read().decode("utf-8", "replace").split("\0")
    except OSError:
        return False
    return any(a == "-s" and b == session for a, b in zip(argv, argv[1:]))


def oom_order_pass(agentd_pid, can_protect, protect, proc_root="/proc"):
    """Protect agentd and the tmux servers, and put what runs below them back to
    neutral. `protect(pid)` is the one privileged step; it returns False when
    there's no privilege to be had. Returns whether to go on trying it."""
    table = _proc_table(proc_root)
    roots = {p for p, (comm, _) in table.items()
             if comm.startswith("tmux: server") and _is_workspace_tmux(proc_root, p)}
    if agentd_pid in table:
        roots.add(agentd_pid)
    for pid in sorted(roots):
        adj = _oom_adj(proc_root, pid)
        if can_protect and adj is not None and adj > OOM_PROTECT_ADJ:
            can_protect = protect(pid)
    children = {}
    for pid, (_, ppid) in table.items():
        children.setdefault(ppid, []).append(pid)
    stack = [c for root in roots for c in children.get(root, [])]
    below = set()
    while stack:
        pid = stack.pop()
        if pid not in below and pid not in roots:
            below.add(pid)
            stack.extend(children.get(pid, []))
    for pid in below:
        # Only what's been inherited: anything else negative was somebody's choice.
        if _oom_adj(proc_root, pid) == OOM_PROTECT_ADJ:
            try:
                with open(os.path.join(proc_root, str(pid), "oom_score_adj"), "w") as f:
                    f.write("0")
            except OSError:
                pass  # gone, or another uid's
    return can_protect


def _oom_protect(pid):
    out = _sys_capture(["sudo", "-n", "sh", "-c",
                        "echo %d > /proc/%d/oom_score_adj && echo ok" % (OOM_PROTECT_ADJ, pid)],
                       "protect the supervisor and tmux from the OOM killer", timeout=10)
    if out.strip() == "ok":
        return True
    # A strict workspace has no sudo, and asking again every pass would only
    # make noise. Size alone then decides, as it always did.
    log("agentd", "no privilege to protect pid %d from the OOM killer" % pid)
    return False


def oom_order_service():
    """Every 5 s: see `OOM_PROTECT_ADJ`."""
    # Known to have no sudo (a strict workspace): don't try, an attempt is a
    # security event of its own.
    can_protect = _have_sudo()
    while _RUNNING.is_set():
        can_protect = oom_order_pass(os.getpid(), can_protect, _oom_protect)
        time.sleep(5)


# A long-lived guest's agentd was seen holding 934 MB, 84% of it in glibc's
# per-thread arenas and only 43 MB in the main heap: freed memory that long-lived
# threads keep, and nothing else returns. On a guest that is running out of memory
# that is several agents' worth. See docs/memory-management.md.
MALLOC_TRIM_INTERVAL = 60


def malloc_trim():
    """Give freed heap back to the kernel. True if any was released; False also
    where there is no such call (it is glibc's)."""
    try:
        if not _LIBC:
            import ctypes
            _LIBC.append(ctypes.CDLL(None, use_errno=True))
        import ctypes
        return _LIBC[0].malloc_trim(ctypes.c_size_t(0)) == 1
    except Exception:
        return False


# A codereview guest's agentd at 318 MB with the minute's trim running: no
# connection open, the main heap 14 MB, and ~250 MB in glibc's per-thread
# arenas, 13-48 MB each. glibc raises its mmap threshold (up to 32 MB) each time
# a large mapped block is freed; after that, a service thread's large transients
# (a subprocess's output, a big read) come out of its arena instead, and one
# freed in the middle of an arena never goes back, trim or not. Fixed at 128
# KiB, they stay mappings, unmapped the moment they're freed. On glibc 2.39, 24
# threads building 30 MB transients: 833 MB kept as it was, 93 MB fixed (83 MB
# with the trim). Capping the arenas instead made it worse. From <malloc.h>.
M_MMAP_THRESHOLD = -3
MALLOC_MMAP_THRESHOLD = 128 * 1024


def fix_mmap_threshold(threshold=MALLOC_MMAP_THRESHOLD):
    """Fix glibc's mmap threshold at `threshold` (which also stops it moving).
    First thing in main(), before any thread allocates. True if it took;
    False also where it's not glibc."""
    try:
        if not _LIBC:
            import ctypes
            _LIBC.append(ctypes.CDLL(None, use_errno=True))
        import ctypes
        return _LIBC[0].mallopt(ctypes.c_int(M_MMAP_THRESHOLD), ctypes.c_int(threshold)) == 1
    except Exception:
        return False


# How often agentd says what it holds (its log): resident memory, threads,
# open bridges. One line, so a report of it growing says where.
MEMORY_REPORT_INTERVAL = 600


def memory_report():
    rss = hwm = "?"
    try:
        with open("/proc/self/status") as f:
            for line in f:
                if line.startswith("VmRSS:"):
                    rss = line.split()[1]
                elif line.startswith("VmHWM:"):
                    hwm = line.split()[1]
    except OSError:
        pass
    with _BRIDGES_LOCK:
        bridges = len(_BRIDGES)
    return "rss %s kB (peak %s kB), %d threads, %d bridges" % (
        rss, hwm, threading.active_count(), bridges)


def malloc_trim_service():
    since_report = 0
    while _RUNNING.is_set():
        time.sleep(MALLOC_TRIM_INTERVAL)
        malloc_trim()
        since_report += MALLOC_TRIM_INTERVAL
        if since_report >= MEMORY_REPORT_INTERVAL:
            since_report = 0
            log("agentd", "memory: " + memory_report())


def vmstat_loop_service():
    """Aggregate CPU% / mem / load / disk → vmstat.txt every 1.5s."""
    prev_idle = 0
    prev_total = 0
    while _RUNNING.is_set():
        u = n = s = idle = iow = irq = sirq = steal = 0
        try:
            with open("/proc/stat", "r") as f:
                first = f.readline().split()
            vals = [int(x) for x in first[1:9]]
            while len(vals) < 8:
                vals.append(0)
            u, n, s, idle, iow, irq, sirq, steal = vals[:8]
        except Exception:
            pass
        total = u + n + s + idle + iow + irq + sirq + steal
        didle = idle - prev_idle
        dtotal = total - prev_total
        cpu = 0
        if dtotal > 0:
            cpu = (100 * (dtotal - didle)) // dtotal
        prev_idle = idle
        prev_total = total
        memtotal = 0
        memavail = 0
        try:
            with open("/proc/meminfo", "r") as f:
                for line in f:
                    if line.startswith("MemTotal:"):
                        memtotal = int(line.split()[1])
                    elif line.startswith("MemAvailable:"):
                        memavail = int(line.split()[1])
        except Exception:
            pass
        memused = memtotal - memavail
        psi_some, psi_full = memory_pressure()
        load = "0"
        try:
            with open("/proc/loadavg", "r") as f:
                load = f.read().split(" ")[0] or "0"
        except Exception:
            pass
        diskused = "0"
        disktotal = "0"
        dfout = _sys_capture(["df", "-kP", "/"], "disk usage of the machine")
        rows = dfout.splitlines()
        if len(rows) >= 2:
            cells = rows[1].split()
            if len(cells) >= 3:
                disktotal = cells[1]
                diskused = cells[2]
        content = ("cpu %s\nmem_used_kb %s\nmem_total_kb %s\nload %s\n"
                   "disk_used_kb %s\ndisk_total_kb %s\n"
                   "mem_psi_some %s\nmem_psi_full %s\n"
                   % (cpu, memused, memtotal, load, diskused, disktotal,
                      psi_some, psi_full))
        _atomic_publish(".vmstat.tmp", "vmstat.txt", content)
        time.sleep(1.5)


# How the host tells a guest that is alive from one that has frozen. A process
# has to be spawned for the beat to go out: under memory exhaustion agentd itself
# (protected from the OOM killer, see oom_order_service) can keep running while
# nothing new can start, and a loop that only read /proc would go on reporting.
# A wedged spawn stops the beats too, which is the point. GuestLiveness.swift
# reads the file and counts on it changing about this often.
LIVENESS_INTERVAL = 60
LIVENESS_SPAWN_TIMEOUT = 30


def liveness_probe(argv=("/usr/bin/true",)):
    """Milliseconds it took to run a small process, or None if it couldn't."""
    started = time.monotonic()
    try:
        subprocess.run(list(argv), stdin=_DEVNULL, stdout=_DEVNULL, stderr=_DEVNULL,
                       timeout=LIVENESS_SPAWN_TIMEOUT, check=True)
    except (OSError, subprocess.SubprocessError) as e:
        log("liveness", "couldn't run a process: %s" % e)
        return None
    return int((time.monotonic() - started) * 1000)


def liveness_beat(seq, probe=liveness_probe):
    """Publish a heartbeat, only if a process could be run."""
    ms = probe()
    if ms is None:
        return False
    return _atomic_publish(".liveness.tmp", "liveness.txt",
                           "%d %d %d\n" % (os.getpid(), seq, ms))


def liveness_service():
    seq = 0
    while _RUNNING.is_set():
        seq += 1
        liveness_beat(seq)
        time.sleep(LIVENESS_INTERVAL)


def ports_loop_service():
    """Listening sockets → ports.txt every 3s (`ss -tulnpH`, sudo if possible).

    The unprivileged snapshot is taken every time; the privileged one only when
    the socket set changes, because `sudo` is setuid root and a `cred_gain` every
    three seconds is a security event on a timer."""
    while _RUNNING.is_set():
        try:
            # Unprivileged FIRST, and the privileged one only when the set of
            # sockets has actually changed.
            #
            # `ss -p` names the process behind a socket only for our own uid, so
            # sudo is what fills in the system daemons -- 8 of 8 lines named
            # rather than 2 of 8, measured. But this loop runs every three
            # seconds and `sudo` is setuid root: the exec raises euid to 0 before
            # any policy has a say, so the sentry reports a `cred_gain` every
            # three seconds, forever, on every workspace. A security event that
            # arrives on a timer is one the user learns to ignore, which is the
            # worst thing an event stream can teach.
            #
            # The socket set is nearly always unchanged, so this keeps the full
            # output and makes the privileged call rare instead of constant.
            plain = _sys_capture(["ss", "-tulnpH"], "listening ports")
            key = "\n".join(sorted(line.split("users:")[0].strip()
                                   for line in plain.splitlines()
                                   if line.strip()))
            if key and key == _PORTS_CACHE.get("key") and _PORTS_CACHE.get("out"):
                out = _PORTS_CACHE["out"]
            elif _have_sudo():
                p = subprocess.run(["sudo", "-n", "ss", "-tulnpH"],
                                   capture_output=True, text=True,
                                   env=_sys_env())
                out = p.stdout if p.returncode == 0 else plain
                _PORTS_CACHE.update(key=key, out=out)
            else:
                out = plain
                _PORTS_CACHE.update(key=key, out=out)
        except Exception:
            out = _sys_capture(["ss", "-tulnH"], "listening ports")
        _atomic_publish(".ports.tmp", "ports.txt", out)
        time.sleep(3)


def _docker_running():
    """dockerd is up (its pid file names a live process)."""
    for path in ("/run/docker.pid", "/var/run/docker.pid"):
        try:
            with open(path) as f:
                pid = int(f.read().strip() or 0)
        except (OSError, ValueError):
            continue
        if pid > 0 and os.path.exists("/proc/%d" % pid):
            return True
    return False


def docker_loop_service():
    """Container list (NDJSON) → docker.txt every 2s; gated dashboard extras."""
    tick = 0
    vol_sizes = {}   # name -> human size, from the slow `docker system df` probe
    while _RUNNING.is_set():
        watched = os.path.exists(os.path.join(OUTBOX, ".docker-watch"))
        # dockerd starts on demand (docker.socket): this loop asking every
        # two seconds must not be the demand. Not running and nobody looking
        # at the dashboard: no containers to list. The dashboard open is a
        # demand, and starts it.
        if not watched and not _docker_running():
            _atomic_publish(".docker.tmp", "docker.txt", "")
            tick = 0
            time.sleep(2)
            continue
        out = _sys_capture_docker(["docker", "ps", "-a", "--no-trunc",
                        "--format", "{{json .}}"], failed=None)
        # No answer in time says nothing about the containers: the last list
        # stands (an empty one would let Memory saver shut them down).
        if out is not None:
            _atomic_publish(".docker.tmp", "docker.txt", out)
        if watched:
            s = _sys_capture_docker(["docker", "stats", "--no-stream",
                          "--format", "{{json .}}"])
            if s:
                _atomic_publish(".docker-stats.tmp", "docker-stats.txt", s)
            i = _sys_capture_docker(["docker", "images", "--format", "{{json .}}"])
            if i:
                _atomic_publish(".docker-images.tmp", "docker-images.txt", i)
            # binfmt_misc: which qemu interpreters are registered AND enabled.
            b = ""
            for qf in sorted(glob.glob("/proc/sys/fs/binfmt_misc/qemu-*")):
                try:
                    with open(qf, "r") as f:
                        head = f.readline()
                except OSError:
                    continue
                if head.startswith("enabled"):
                    b += " " + os.path.basename(qf)[len("qemu-"):]
            _atomic_publish(".docker-binfmt.tmp", "docker-binfmt.txt",
                            b[1:] if b.startswith(" ") else b)
            # Per-running-container architecture: one "id<TAB>arch" line each.
            a = ""
            for cid in _sys_capture_docker(["docker", "ps", "-q"]).split():
                img = _capture(
                    ["docker", "inspect", "--format", "{{.Image}}", cid],
                    timeout=DOCKER_STATUS_TIMEOUT).strip()
                ar = _capture(
                    ["docker", "image", "inspect", "--format",
                     "{{.Architecture}}{{if .Variant}}/{{.Variant}}{{end}}",
                     img], timeout=DOCKER_STATUS_TIMEOUT).strip()
                a += "%s\t%s\n" % (cid, ar)
            _atomic_publish(".docker-arch.tmp", "docker-arch.txt", a)
            # Volumes: one inspect call covers every volume (cheap). Sizes need
            # `docker system df -v` — the daemon walks each volume tree for it —
            # so probe those on a slower cadence and merge by name.
            if tick % 5 == 0:
                try:
                    df = json.loads(_capture(
                        ["docker", "system", "df", "-v",
                         "--format", "{{json .}}"], timeout=120) or "{}")
                    vol_sizes = {d.get("Name", ""): d.get("Size", "")
                                 for d in df.get("Volumes") or []}
                except ValueError:
                    vol_sizes = {}
            names = _sys_capture_docker(["docker", "volume", "ls", "-q"]).split()
            v = ""
            if names:
                for line in _sys_capture_docker(["docker", "volume", "inspect",
                                      "--format", "{{json .}}"]
                                     + names).splitlines():
                    try:
                        d = json.loads(line)
                    except ValueError:
                        continue
                    d["Size"] = vol_sizes.get(d.get("Name", ""), "")
                    v += json.dumps(d) + "\n"
            _atomic_publish(".docker-volumes.tmp", "docker-volumes.txt", v)
            tick += 1
        else:
            tick = 0   # next dashboard open re-probes sizes immediately
        time.sleep(2)


# ── docker command windows / lifecycle ──────────────────────────────────────
def _docker_attach_label_loop(win, cid):
    """Label a docker-attach tab with the container's FOREGROUND process."""
    while _tmux_ok("list-panes", "-t", win):
        out = _sys_capture_docker(["docker", "top", cid, "-eo", "stat,comm"])
        fg = ""
        for line in out.splitlines()[1:]:
            toks = line.split()
            if len(toks) >= 2 and "+" in toks[0]:
                fg = toks[1]
        if fg:
            _set_window_option(win, "@label", fg)
        time.sleep(2)


def _docker_attach(arg):
    cid, sh = _sp(arg)
    if sh == arg:   # no shell provided → default sh
        sh = "sh"
    cmd = ("docker exec -it %s %s || { echo; echo bromure: attach failed. is %s"
           " in this container -- try shell sh; echo Press Enter to close; "
           "read _; }" % (cid, sh, sh))
    win = _new_window(command=cmd)
    if win:
        _set_window_option(win, "@container", cid)
        _set_window_option(win, "@label", sh)
        threading.Thread(target=_docker_attach_label_loop, args=(win, cid),
                         daemon=True).start()


def _docker_logs(arg):
    cid = arg
    cmd = ("docker logs -f %s; echo; echo bromure: log stream ended -- press "
           "Enter to close; read _" % cid)
    win = _new_window(command=cmd)
    if win:
        _set_window_option(win, "@container", cid)
        _set_window_option(win, "@label", "Logs")


def _docker_simple(op_args, arg):
    """docker start/stop/remove: run, surface stderr to the host on failure."""
    p = subprocess.run(["docker"] + op_args + [arg], capture_output=True,
                       text=True)
    if p.returncode != 0:
        docker_err(p.stderr)


def _docker_binfmt(enable):
    if enable:
        try:
            open(os.path.join(os.path.expanduser("~"),
                              ".bromure-binfmt-enabled"), "w").close()
        except OSError:
            pass
        p = _run_unconfined(
            ["docker", "run", "--privileged", "--rm", "tonistiigi/binfmt",
             "--install", "all"],
            reason="binfmt: a fixed image name, no workspace input, and "
                   "--privileged cannot be confined anyway",
            capture_output=True, text=True)
    else:
        try:
            os.unlink(os.path.join(os.path.expanduser("~"),
                                   ".bromure-binfmt-enabled"))
        except OSError:
            pass
        p = _run_unconfined(
            ["docker", "run", "--privileged", "--rm", "tonistiigi/binfmt",
             "--uninstall", "qemu-*"],
            reason="binfmt: a fixed image name, no workspace input, and "
                   "--privileged cannot be confined anyway",
            capture_output=True, text=True)
    if p.returncode != 0:
        docker_err(p.stderr)


_PROXY_ENV_LINES = (
    'http_proxy=http://host.docker.internal:%d' % HTTP_PROXY_TCP_PORT,
    'https_proxy=http://host.docker.internal:%d' % HTTP_PROXY_TCP_PORT,
    'HTTP_PROXY=http://host.docker.internal:%d' % HTTP_PROXY_TCP_PORT,
    'HTTPS_PROXY=http://host.docker.internal:%d' % HTTP_PROXY_TCP_PORT,
    'no_proxy=localhost,127.0.0.1,::1',
    'NO_PROXY=localhost,127.0.0.1,::1',
    'NODE_EXTRA_CA_CERTS=/etc/ssl/certs/bromure-ca.pem',
    'REQUESTS_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt',
    'SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt',
    'CURL_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt',
    'GIT_SSL_CAINFO=/etc/ssl/certs/ca-certificates.crt',
    'PIP_CERT=/etc/ssl/certs/ca-certificates.crt',
    'AWS_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt',
    'CLOUDSDK_CORE_CUSTOM_CA_CERTS_FILE=/etc/ssl/certs/ca-certificates.crt',
    'GRPC_DEFAULT_SSL_ROOTS_FILE_PATH=/etc/ssl/certs/ca-certificates.crt',
    'SSL_CERT_DIR=/etc/ssl/certs',
)

_ENV_EXTRACT_CMD = (
    "timeout 5 env -i PATH=/usr/bin:/bin bash -c "
    "'[ -r %(meta)s/api_key.env ] && "
    ". %(meta)s/api_key.env 2>/dev/null; env' 2>/dev/null "
    "| grep -E '^[A-Za-z_][A-Za-z0-9_]*=' "
    "| grep -vE '^(PATH|PWD|SHLVL|_|SHELL|HOME|HOSTNAME)='") % {"meta": META}


def _docker_run(arg):
    """Launch a container with host-injected env/proxy forwarding.

    arg = "<mode> <it> <tag> <img> <full docker run …>" where
    mode ∈ none|env|proxy|both selects which host-injected env to forward.
    """
    rmode, rrest = _sp(arg)
    rit, rrest2 = _sp(rrest)
    rtag, rrest3 = _sp(rrest2)
    rimg, rcmd = _sp(rrest3)

    ef = None
    extra = ""
    # env/both: forward the host-injected TOKENS (dynamic fakes) from api_key.env.
    if rmode in ("env", "both"):
        fd, ef = tempfile.mkstemp()
        os.close(fd)
        extracted = _capture(["bash", "-c", _ENV_EXTRACT_CMD])
        try:
            with open(ef, "a") as f:
                f.write(extracted)
        except OSError:
            pass
    # proxy/both: route through the VM's MITM proxy + trust the MITM CA.
    if rmode in ("proxy", "both"):
        if ef is None:
            fd, ef = tempfile.mkstemp()
            os.close(fd)
        try:
            with open(ef, "a") as f:
                for ln in _PROXY_ENV_LINES:
                    f.write(ln + "\n")
        except OSError:
            pass
        extra = extra + " --add-host=host.docker.internal:host-gateway"
        if os.access("/etc/ssl/certs/ca-certificates.crt", os.R_OK):
            extra += (" -v /etc/ssl/certs/ca-certificates.crt:"
                      "/etc/ssl/certs/ca-certificates.crt:ro")
        if os.access("/etc/ssl/certs/bromure-ca.pem", os.R_OK):
            extra += (" -v /etc/ssl/certs/bromure-ca.pem:"
                      "/etc/ssl/certs/bromure-ca.pem:ro")
    if ef:
        extra = "--env-file %s %s" % (ef, extra)

    if extra:
        full = rcmd.replace("docker run ", "docker run " + extra + " ", 1)
    else:
        full = rcmd

    if rit == "1":
        # Interactive (-it): run in a fresh tmux window so the user drives it.
        win = _new_window(command=full)
        if win:
            if rtag != "-":
                _set_window_option(win, "@container", rtag)
        else:
            docker_err("failed to open interactive container")
    else:
        # Detached: if the image isn't local, pull it first + report progress.
        if rimg != "-" and _run_unconfined(
                ["docker", "image", "inspect", rimg],
                reason="docker image inspect: the image name comes from the host",
                stdout=_DEVNULL, stderr=_DEVNULL).returncode != 0:
            docker_run_status("pulling", rimg, 0, 0)
            dl = 0
            tot = 0
            try:
                proc = subprocess.Popen(
                    ["docker", "pull", rimg], stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT, text=True)
                for pl in proc.stdout:
                    if "Pulling fs layer" in pl:
                        tot += 1
                        docker_run_status("pulling", rimg, dl, tot)
                    elif "Pull complete" in pl:
                        dl += 1
                        docker_run_status("pulling", rimg, dl, tot)
                proc.wait()
            except Exception:
                pass
        docker_run_status("starting", rimg, 0, 0)
        p = _run_unconfined(
            ["bash", "-c", full],
            reason="docker run: the command line comes from the host, not from "
                   "workspace content, and docker is revoked under strict",
            stdout=_DEVNULL, stderr=subprocess.PIPE, text=True)
        if p.returncode != 0:
            docker_err(p.stderr)
        docker_run_status_clear()
        if ef:
            try:
                os.unlink(ef)
            except OSError:
                pass


# ── command loop: consume cmd-*.txt from the outbox ─────────────────────────
def _bg(target, *args):
    """Run a command handler on a daemon thread (the shell backgrounds these)."""
    threading.Thread(target=target, args=args, daemon=True).start()


def _fields(arg, n):
    """`set -- $arg` then pad to n positional fields (empty when absent)."""
    f = arg.split()
    while len(f) < n:
        f.append("")
    return f


def _dispatch_command(action, arg):
    if action == "new-tab":
        ensure_sandbox_server("new tab")
        _tmux_ok("new-window", "-t", TMUX_S, "-c", HOME)
    elif action == "select-tab":
        _tmux_ok("select-window", "-t", "%s:%s" % (TMUX_S, arg))
    elif action == "close-tab":
        _tmux_ok("kill-window", "-t", "%s:%s" % (TMUX_S, arg))
    elif action == "worktree-create":
        # Fields 1-4 are base64; field 5 (tool) is passed RAW (matches "$5").
        # Optional 6th, raw: "background" opens the tab behind the current
        # one (a delegate's tab — the user is looking at the delegator).
        # Optional 7th, base64: the branch to start from (default: the
        # folder's current commit). A placeholder "-" fills the 6th then.
        # Optional 8th, base64: the host's launch flags for the agent (its
        # role/autonomy flags — what a session in a plain folder gets).
        f = _fields(arg, 8)
        _bg(_worktree_create, _b64d(f[0]), _b64d(f[1]), _b64d(f[2]),
            _b64d(f[3]), f[4], False, False, f[5] == "background",
            _b64d(f[6]) if f[6] else "", _b64d(f[7]) if f[7] else "")
    elif action == "automation-run":
        # Same field layout as worktree-create; falls back to a plain agent
        # tab when the path isn't a git repo. Optional 6th field: run mode
        # ("task" = coding-board task -> the run gets the board MCP tools).
        # Optional 7th (base64): the commit / origin ref a review run's
        # worktree starts from.
        # Optional 8th (base64): the model a task's agent starts on.
        f = _fields(arg, 8)
        _bg(_automation_run, _b64d(f[0]), _b64d(f[1]), _b64d(f[2]),
            _b64d(f[3]), f[4], _b64d(f[5]) if f[5] else "",
            _b64d(f[6]) if f[6] else "", _b64d(f[7]) if f[7] else "")
    elif action == "automation-finish":
        f = _fields(arg, 1)
        _bg(_automation_finish, _b64d(f[0]))
    elif action == "agent-tab":
        # Home screen session: an interactive agent tab in a folder. Fields
        # 1-3 base64 (cwd, display, tool); 4 the raw prompt b64 or "-";
        # optional 5 base64 flags (a resume flag); optional 6 raw
        # "background" (see worktree-create).
        f = _fields(arg, 6)
        _bg(_agent_tab, _b64d(f[0]), _b64d(f[1]), _b64d(f[2]),
            f[3] if f[3] else "-", _b64d(f[4]) if f[4] else "",
            f[5] == "background")
    elif action == "task-resume":
        # Coding board: reopen the agent in an existing worktree with a
        # follow-up prompt. Fields 1-5 base64, field 6 the raw prompt b64.
        # Optional 7th, raw: "continue" — resume the agent's own
        # conversation (landing an approved task) instead of a fresh one.
        # Optional 8th (base64): the model it runs on.
        f = _fields(arg, 8)
        _bg(_task_resume, _b64d(f[0]), _b64d(f[1]), _b64d(f[2]),
            _b64d(f[3]), _b64d(f[4]), f[5], f[6] == "continue",
            _b64d(f[7]) if f[7] else "")
    elif action == "worktree-merge":
        # Optional 6th field: merge mode ("merge" default, "squash");
        # optional 7th: autonomy ("ask" default, "auto" = board merges,
        # which commit without asking).
        f = _fields(arg, 7)
        _bg(_worktree_merge, _b64d(f[0]), _b64d(f[1]), _b64d(f[2]),
            _b64d(f[3]), _b64d(f[4]), _b64d(f[5]) or "merge",
            _b64d(f[6]) or "ask")
    elif action == "worktree-pr":
        f = _fields(arg, 5)
        _bg(_worktree_pr, _b64d(f[0]), _b64d(f[1]), _b64d(f[2]),
            _b64d(f[3]), _b64d(f[4]))
    elif action == "worktree-remove":
        f = _fields(arg, 2)
        _bg(_worktree_remove, _b64d(f[0]), _b64d(f[1]))
    elif action == "worktree-unregister":
        # Keep the checkout, but don't reopen it at boot any more.
        f = _fields(arg, 2)
        root = _b64d(f[0])
        if root:
            _wt_registry_del(os.path.basename(root), _b64d(f[1]))
    elif action == "worktree-resolve":
        f = _fields(arg, 2)
        _bg(_worktree_resolve, _b64d(f[0]), _b64d(f[1]))
    elif action == "worktree-terminal":
        f = _fields(arg, 2)
        _bg(_worktree_terminal, _b64d(f[0]), _b64d(f[1]))
    elif action == "docker-attach":
        _docker_attach(arg)
    elif action == "docker-logs":
        _docker_logs(arg)
    elif action == "docker-start":
        _bg(_docker_simple, ["start"], arg)
    elif action == "docker-stop":
        _bg(_docker_simple, ["stop"], arg)
    elif action == "docker-remove":
        _bg(_docker_simple, ["rm", "-f"], arg)
    elif action == "docker-volume-create":
        _bg(_docker_simple, ["volume", "create"], arg)
    elif action == "docker-volume-remove":
        # No -f: removing an in-use volume must fail loudly (docker-error.txt
        # → dashboard banner), not silently skip.
        _bg(_docker_simple, ["volume", "rm"], arg)
    elif action == "docker-binfmt":
        _bg(_docker_binfmt, True)
    elif action == "docker-binfmt-off":
        _bg(_docker_binfmt, False)
    elif action == "docker-run":
        _bg(_docker_run, arg)
    elif action == "soft-reboot":
        log("tabs", "soft-reboot triggered (halt → host relaunch)")
        try:
            os.sync()
        except Exception:
            pass
        if _have_sudo():
            subprocess.run(["sudo", "poweroff"])
        elif _SANDBOX.get("control_socket"):
            _sandbox_ctl("poweroff", timeout=30.0)
    else:
        log("tabs", "unknown action '%s'" % action)


def command_loop_service():
    """Consume cmd-<action>.txt files from the outbox (port of command_loop)."""
    while _RUNNING.is_set():
        # Gate on the session existing: kitty (here, the startup one-shot)
        # creates it, and a command that races VM boot must wait, not fail.
        if os.path.isdir(OUTBOX) and _has_session():
            for f in sorted(glob.glob(os.path.join(OUTBOX, "cmd-*.txt"))):
                if not os.path.exists(f):
                    continue
                try:
                    with open(f, "r") as fh:
                        line = fh.readline()
                    if line.endswith("\n"):
                        line = line[:-1]
                except OSError:
                    line = ""
                try:
                    os.remove(f)
                except OSError:
                    pass
                action, arg = _sp(line)
                log("tabs", "got cmd action=%s arg=%s" % (action, arg))
                try:
                    _dispatch_command(action, arg)
                except Exception:
                    log("tabs", "command %s failed:\n%s"
                        % (action, traceback.format_exc()))
                # Publish immediately so the new/closed/renamed tab reaches the
                # host now, not up to 0.7s later on the next roster tick.
                try:
                    publish_roster()
                except Exception:
                    pass
        time.sleep(0.1)


# ── session lifecycle ───────────────────────────────────────────────────────
def _sentry_requirement():
    try:
        with open(OPENSHELL_SPEC) as f:
            spec = json.load(f)
    except (OSError, ValueError):
        return None
    return ((spec.get("sentry") or {}) if isinstance(spec, dict) else {}).get("requirement")


def _sentry_state():
    try:
        with open(SENTRY_STATUS) as f:
            return (json.load(f) or {}).get("sentry")
    except (OSError, ValueError):
        return None


def _unit_active(unit):
    try:
        return subprocess.run(["systemctl", "is-active", "--quiet", unit],
                              timeout=10).returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        return False


def _await_hard_sentry(deadline_s=SENTRY_SETTLE_S, poll=1.0, grace=10.0):
    """`requirement: hard` = no agent code before the sentry watches.

    The loader runs in its own unit (see task_strict_sandbox); this holds the
    session until it has settled -- running, or unavailable with its reason
    (the host then refuses per the requirement). It stops waiting when the
    loader's unit is gone without a verdict, and after the loader's own worst
    case, so a dead loader can't hold the workspace forever. Meanwhile the
    status says `waiting`, which the host shows. Returns the final state.
    """
    if _sentry_requirement() != "hard":
        return None
    started = time.time()
    last_log = 0.0
    while True:
        state = _sentry_state()
        if state in ("running", "unavailable", "off"):
            break
        # A few seconds' grace: the unit may not be listed active yet.
        if time.time() - started > grace and not _unit_active(SENTRY_UNIT):
            log("sentry", "the loader ended without a verdict (state %r); starting the "
                          "session — the host judges the missing sentry" % state)
            break
        if time.time() - started > deadline_s:
            log("sentry", "no verdict after %.0fs; starting the session" % deadline_s)
            break
        if time.time() - last_log >= 60:
            last_log = time.time()
            log("sentry", "requirement hard: holding the session until the sentry "
                          "settles (%s)" % (state or "no status yet"))
        time.sleep(poll)
    log("sentry", "settled after %.0fs: %s" % (time.time() - started, state))
    return state


def create_session():
    """Create the single tmux session the tabs live in (startup one-shot).

    Under a sandbox agentd never creates it: bromure-sandboxd starts the server
    inside the ruleset and is the only thing that can. agentd asks, waits, and
    then only applies the options and key bindings. If no server appears, it
    stops — an unsandboxed session would be worse than none.
    """
    if _STRICT_UNAPPLIED:
        log("session", "strict sandbox requested but not applied; refusing to "
                       "start an unconfined session")
        return
    if openshell_requested():
        _await_hard_sentry()
        started = time.time()
        if not ensure_sandbox_server("session startup"):
            log("session", "gave up after %.0fs (%s); not starting a session"
                % (time.time() - started,
                   _SANDBOX.get("degraded_reason")
                   or _SANDBOX.get("server_error") or "supervisor unavailable"))
            return
    else:
        _tmux_ok("new-session", "-d", "-s", TMUX_S, "-c", HOME)

    # allow-passthrough follows the host's terminal-graphics opt-in
    # (default off): guest escapes must not reach the host surface raw —
    # kitty graphics = host-side decoding of untrusted bytes + UI spoofing.
    # Host ghostty mirrors the same setting via image-storage-limit.
    _tmux_ok("set-option", "-g", "allow-passthrough",
             "on" if _terminal_graphics_enabled() else "off")
    _tmux_ok("set-option", "-s", "set-clipboard", "on")
    # Wheel-scroll bridge. The attached client keeps the host surface in the
    # alternate screen, so ghostty has no scrollback of its own and would
    # fake arrow keys for wheel ticks (= shell history at a prompt). Instead
    # the host injects one of these private sequences per wheel line (see
    # TerminalSurfaceView.scrollWheel) and we route it per pane state:
    #   1. Pane app tracks the mouse (claude, vim +mouse, htop): hand it a
    #      real SGR wheel event (send-keys -H = raw bytes to the pane app;
    #      coords 1;1 — claude scrolls its transcript wherever the wheel
    #      lands). Arrow keys here would be misread — Claude Code walks its
    #      prompt history and shows "the mouse is sending arrow up and down".
    #      This branch also catches wheel ticks the host mistook for
    #      uncaptured: tmux flaps the client's mouse modes off/on around
    #      every redraw, so ghostty_surface_mouse_captured races false while
    #      claude scrolls. #{mouse_any_flag} is the pane's own state — no
    #      flap.
    #   2. Alt-screen app without mouse (less, plain vim): arrow keys, same
    #      split tmux's native wheel handling makes.
    #   3. Plain shell: scroll tmux history via copy-mode.
    # Bound in both copy-mode tables so vi mode-keys keeps scrolling. Re-run
    # on every daemon start, so a restart refreshes a live session's bindings.
    #
    # Every scroll also parks the copy cursor on the view's top line. On a
    # resize tmux keeps the cursor's line and puts it on row 0
    # (window_copy_resize); left where scroll-up leaves it — the bottom row —
    # each resize dropped the view a whole screen. Switching windows moves
    # size authority between clients of different sizes, so a few switches
    # landed a scrolled-back terminal at the bottom (issue #51). Anchored on
    # the top line, a resize keeps the view where it was. The guard: a
    # scroll-down that reaches the bottom ends copy-mode (-e). Not while a
    # keyboard selection is up: top-line moves the selection's end to the
    # cursor, so a wheel tick would collapse it onto the top row. (The root
    # User0 needs no guard: it only fires outside copy-mode, and the
    # copy-mode it enters starts with no selection.)
    top = "if -F '#{&&:#{pane_in_mode},#{!=:#{selection_present},1}}' 'send-keys -X top-line'"
    _tmux_ok("set-option", "-s", "user-keys[0]", "\x1b[1000001~")
    _tmux_ok("set-option", "-s", "user-keys[1]", "\x1b[1000002~")
    _tmux_ok("bind-key", "-n", "User0", "if", "-F", "#{mouse_any_flag}",
             "send-keys -H 1b 5b 3c 36 34 3b 31 3b 31 4d",   # \x1b[<64;1;1M
             "if -F '#{alternate_on}' 'send-keys Up' "
             "'copy-mode -e ; send-keys -X scroll-up ; send-keys -X top-line'")
    _tmux_ok("bind-key", "-n", "User1", "if", "-F", "#{mouse_any_flag}",
             "send-keys -H 1b 5b 3c 36 35 3b 31 3b 31 4d",   # \x1b[<65;1;1M
             "if -F '#{alternate_on}' 'send-keys Down'")
    for table in ("copy-mode", "copy-mode-vi"):
        _tmux_ok("bind-key", "-T", table, "User0", "send-keys -X scroll-up ; " + top)
        _tmux_ok("bind-key", "-T", table, "User1", "send-keys -X scroll-down ; " + top)

    # The session exists, so agent code is now possible. Tell the supervisor,
    # which tells the sentry to leave its boot phase. Announced from HERE rather
    # than when the server started: under strict the supervisor is started before
    # the revocation, so the earlier moment labelled the revocation's own bind
    # mounts as session activity.
    if _SANDBOX.get("control_socket"):
        _sandbox_ctl("session_ready", timeout=10.0)
        _SANDBOX_READY.set()


# Consecutive "it's gone" answers before the VM powers off.
SESSION_GONE_PROBES = 3


def _session_over(state, gone):
    """(whether the session is over, the "gone" streak) after one more probe."""
    gone = gone + 1 if state is False else 0
    return gone >= SESSION_GONE_PROBES, gone


def session_monitor_service():
    """Watch the tmux session; when it dies (user closed the last window, or the
    OS is rebooting) poweroff — VZ guestDidStop fires and the host decides
    relaunch (reboot marker) vs teardown. Mirrors the kitty foreground's
    post-exit `signal_reboot_if_pending; poweroff`."""
    seen, gone = False, 0
    while _RUNNING.is_set():
        state = _session_state()
        seen = seen or state is True
        over, gone = _session_over(state, gone)
        if seen and over:
            signal_reboot_if_pending()
            log("tabs", "session over — powering off")
            try:
                os.sync()
            except Exception:
                pass
            p = (subprocess.run(["sudo", "poweroff"], capture_output=True)
                 if _have_sudo()
                 else subprocess.CompletedProcess([], 1, b"", b""))
            if p.returncode != 0 and _SANDBOX.get("control_socket"):
                # Under the strict sandbox there is no sudo left, so the call
                # above fails silently and the VM stays up after the user closed
                # their last window. A restarted agentd would then ask for a
                # fresh session and resurrect a workspace they had finished
                # with. The supervisor still has root; ask it.
                log("tabs", "sudo poweroff unavailable; asking the supervisor")
                _sandbox_ctl("poweroff", timeout=30.0)
            _RUNNING.clear()
            return
        time.sleep(0.7)


# ─────────── §8b Home storage (ext4 image: format / mount / seed / migrate) ─
# For ext4-model workspaces the host attaches a sparse raw image as a second
# virtio-blk device and writes /mnt/bromure-meta/home.mode:
#   virtiofs → legacy home share; nothing to do here.
#   ext4     → format the device if blank, mount it OVER /home/ubuntu
#              (shadowing the tiny virtiofs bootstrap share that got us
#              running), apply the home seed, then let the session start.
#   migrate  → one-time upgrade boot: the old virtiofs home is still at
#              /home/ubuntu; copy it into the blank image (progress →
#              outbox/home-migrate.txt), then mount + seed like ext4 and
#              drop outbox/home-migrated.txt so the host stamps the profile.
# All of this runs BEFORE create_session(), so the tmux session (and every
# shell in it) only ever sees the final home.

HOME_LABEL = "bromure-home"
HOME_MOUNT = "/home/ubuntu"
HOME_STAGING = "/mnt/bromure-newhome"
# Dotfile stamped at the fs root once a migration copy completed — makes a
# crashed post-copy boot skip the (already finished) copy on retry.
HOME_MIGRATED_STAMP = ".bromure-home-migrated"
SEED_DIR = os.path.join(META, "home-seed")


def _read_text(path):
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return ""


def _home_mode():
    return _read_text(os.path.join(META, "home.mode")) or "virtiofs"


def _mountinfo():
    """/proc/self/mountinfo as [(major:minor, mount point, fstype, source)],
    in mount order. Read directly: no findmnt process, no udev."""
    out = []
    try:
        with open("/proc/self/mountinfo") as f:
            for line in f:
                left, _, right = line.partition(" - ")
                l, r = left.split(), right.split()
                if len(l) >= 5 and len(r) >= 2:
                    mp = l[4].replace("\\040", " ")
                    out.append((l[2], mp, r[0], r[1]))
    except OSError:
        pass
    return out


def _home_mounted_fstype():
    """Filesystem type of the TOP mount at /home/ubuntu ('' if none)."""
    fstype = ""
    for _, mp, fs, _ in _mountinfo():
        if mp == HOME_MOUNT:
            fstype = fs      # the last one listed is on top
    return fstype


def _device_mounted(dev):
    """True when block device `dev` is mounted somewhere."""
    try:
        st = os.stat(dev)
        want = "%d:%d" % (os.major(st.st_rdev), os.minor(st.st_rdev))
    except OSError:
        return False
    return any(mm == want for mm, _, _, _ in _mountinfo())


# What is on a block device, asked of the device itself as root (libblkid's
# low-level probe, the ext4 superblock): never the udev database, which a
# boot may not have filled yet and which an unprivileged lsblk reads. The
# decision to FORMAT the home rests on this: BLKID_RC=2 is libblkid's "no
# signature found".
_BLOCKDEV_PROBE = r"""
dev="$1"
blkid -p -o export "$dev" 2>/dev/null
echo "BLKID_RC=$?"
echo "DEV_BYTES=$(blockdev --getsize64 "$dev" 2>/dev/null)"
dumpe2fs -h "$dev" 2>/dev/null | sed -n -e 's/^Filesystem state: */FS_STATE=/p' \
    -e 's/^Filesystem features: */FS_FEATURES=/p' -e 's/^Block count: */FS_BLOCKS=/p' \
    -e 's/^Block size: */FS_BLOCK_SIZE=/p'
"""


def _probe_blockdev(dev):
    """{"TYPE", "LABEL", "BLKID_RC", "DEV_BYTES", "FS_STATE", …} for `dev`,
    or None when it couldn't be probed at all (no sudo, the probe failed)."""
    if not _have_sudo():
        return None
    try:
        p = subprocess.run(["sudo", "sh", "-c", _BLOCKDEV_PROBE, "sh", dev],
                           capture_output=True, text=True, errors="replace", timeout=30,
                           env=_sys_env())
    except (OSError, subprocess.TimeoutExpired):
        return None
    info = {}
    for line in p.stdout.splitlines():
        k, sep, v = line.partition("=")
        if sep:
            info[k.strip()] = v.strip()
    if "BLKID_RC" not in info:
        return None
    return info


def _blockdev_is_blank(info):
    """True only on a positive "nothing there": libblkid found no signature."""
    return bool(info) and info.get("BLKID_RC") == "2" and not info.get("TYPE")


def _candidate_home_disks():
    """Whole disks without partitions, from sysfs (the system disk always
    has partitions): where a home image can be."""
    skip = ("loop", "ram", "zram", "dm-", "sr", "nbd", "md", "fd")
    out = []
    try:
        names = sorted(os.listdir("/sys/block"))
    except OSError:
        return out
    for name in names:
        if name.startswith(skip):
            continue
        base = "/sys/block/" + name
        try:
            parts = [c for c in os.listdir(base) if os.path.exists(os.path.join(base, c, "partition"))]
        except OSError:
            continue
        if not parts and os.path.exists("/dev/" + name):
            out.append("/dev/" + name)
    return out


def _find_home_device():
    """Locate the attached home image's block device: (device, probe).
    The formatted home (its label, read off the device), else the first
    blank disk (a first boot). ("", None) when there is none."""
    blank = ("", None)
    for dev in _candidate_home_disks():
        info = _probe_blockdev(dev)
        if info is None:
            continue
        if info.get("LABEL") == HOME_LABEL:
            return dev, info
        if _blockdev_is_blank(info) and not blank[0]:
            blank = (dev, info)
    return blank


def _publish_migrate(phase, done, total):
    """outbox/home-migrate.txt: '<phase> <copied-bytes> <total-bytes>'."""
    try:
        with open(os.path.join(OUTBOX, "home-migrate.txt"), "w") as f:
            f.write("%s %d %d\n" % (phase, done, total))
    except OSError:
        pass


def _migrate_home_into(dev):
    """Copy the (still virtiofs-mounted) /home/ubuntu into the ext4 fs on
    `dev`, publishing progress. Idempotent: a completed copy is stamped
    inside the fs and skipped on retry; a partial copy is simply re-run
    (tar overwrites). Returns True when the fs on `dev` holds the home."""
    _sudo(["mkdir", "-p", HOME_STAGING])
    if _sudo(["mount", "-o", "noatime", dev, HOME_STAGING]).returncode != 0:
        log("home", "migrate: staging mount of %s failed" % dev)
        return False
    try:
        stamp = os.path.join(HOME_STAGING, HOME_MIGRATED_STAMP)
        if os.path.exists(stamp):
            log("home", "migrate: previous copy already complete")
            return True
        # Let the unprivileged copy write to the fresh fs root.
        _sudo(["chown", "ubuntu:ubuntu", HOME_STAGING])
        _sudo(["chmod", "755", HOME_STAGING])

        # Total size lands asynchronously — du over virtiofs can take a
        # while on big homes, and the copy shouldn't wait for it. The
        # host shows plain bytes until total flips nonzero.
        total = [0]

        def _du():
            # Housekeeping, like the probes in `_grow_home_fs`: this runs
            # before the OpenShell supervisor is up, where `_capture` refuses
            # to route (SandboxRoutingError killed this thread, so the
            # progress never got a total).
            out = _sys_capture(["du", "-sb", HOME_MOUNT], "home size for the migration progress",
                               timeout=600)
            try:
                total[0] = int(out.split()[0])
            except (ValueError, IndexError):
                pass

        threading.Thread(target=_du, daemon=True).start()
        _publish_migrate("copy", 0, 0)

        # tar|tar preserves modes/mtimes/symlinks/hardlinks. The READ side
        # runs as root so the odd root-owned file (a stray `sudo` artifact
        # in ~) can't abort the copy; the EXTRACT side runs unprivileged so
        # everything lands owned by ubuntu — which is what a home is.
        # Sockets/fifos are session junk; warnings off.
        src = subprocess.Popen(
            ["sudo", "tar", "-cf", "-", "--warning=none", "-C", HOME_MOUNT, "."],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        dst = subprocess.Popen(
            ["tar", "-xpf", "-", "-C", HOME_STAGING],
            stdin=src.stdout, stderr=subprocess.DEVNULL)
        src.stdout.close()
        while dst.poll() is None:
            try:
                st = os.statvfs(HOME_STAGING)
                used = (st.f_blocks - st.f_bfree) * st.f_frsize
            except OSError:
                used = 0
            _publish_migrate("copy", used, total[0])
            time.sleep(0.5)
        src.wait()
        # tar exit 1 on the read side = "file changed while we read it" —
        # expected on a live-ish tree and fine for a home snapshot.
        if dst.returncode != 0 or src.returncode not in (0, 1):
            log("home", "migrate: tar failed (src=%s dst=%s)"
                % (src.returncode, dst.returncode))
            _publish_migrate("error", 0, total[0])
            return False
        _publish_migrate("verify", total[0] or 1, total[0] or 1)
        with open(stamp, "w") as f:
            f.write(time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()) + "\n")
        return True
    finally:
        _sudo(["umount", HOME_STAGING])


# seed.generation as of the last completed apply_home_seed(). Lets agent
# launches check staleness without re-walking the manifest; guarded by
# _SEED_LOCK (the watcher thread and command threads both apply).
_SEED_LOCK = threading.Lock()
_seed_gen_applied = None


def _seed_generation():
    return _read_text(os.path.join(META, "seed.generation"))


def apply_home_seed():
    """Apply /mnt/bromure-meta/home-seed to the (ext4) home per its
    manifest.tsv. Runs unprivileged — everything lands owned by ubuntu.
    Entry format (tab-separated):
      D <perms> <rel>          mkdir -p
      o <perms> <rel>          copy from files/, always overwrite
      m <perms> <rel>          copy from files/ only if missing
      d -      <rel>           delete
      p -      <rel> <prefix>  delete if the file starts with <prefix>
      j -      <rel> <key>     delete if the JSON object has top-level <key>
    """
    global _seed_gen_applied
    # The home is mounted by now: the sweep can find its cache and the
    # user's own Claude versions there.
    _claude_nudge_keys_prefetch()
    with _SEED_LOCK:
        # Capture BEFORE applying: a bump landing mid-apply leaves the
        # marker stale, so the next check runs another pass.
        gen = _seed_generation()
        _apply_home_seed_locked()
        _seed_gen_applied = gen


def _ensure_seed_current():
    """Converge the home to the CURRENT seed generation — call before
    launching an agent. The host bumps seed.generation while preparing a
    restore/clone boot (a clone's fresh per-profile key ships a fresh
    ~/.claude.json approval in the seed), but the re-apply rides
    seed_watcher's 2s poll while automation commands ride the 0.1s command
    loop — so claude could launch with the new key in its env before the
    key's approval landed, and hang on the "use this API key?" prompt.
    Idempotent; a no-op when already current."""
    if _home_mode() == "virtiofs":
        return   # the host writes a virtiofs home directly — never stale
    if _seed_generation() == _seed_gen_applied:
        return
    try:
        apply_home_seed()
        log("home", "seed applied pre-launch (generation %r)" % _seed_gen_applied)
    except Exception:
        log("home", "pre-launch seed apply failed:\n" + traceback.format_exc())


def _apply_home_seed_locked():
    manifest = os.path.join(SEED_DIR, "manifest.tsv")
    if not os.access(manifest, os.R_OK):
        return
    files_root = os.path.join(SEED_DIR, "files")
    with open(manifest) as f:
        lines = f.read().splitlines()
    for line in lines:
        parts = line.split("\t")
        if len(parts) < 3:
            continue
        mode, perms, rel = parts[0], parts[1], parts[2]
        arg = parts[3] if len(parts) > 3 else ""
        # The manifest is host-authored, but stay paranoid about escapes.
        if rel.startswith("/") or ".." in rel.split("/"):
            continue
        dst = os.path.join(HOME_MOUNT, rel)
        try:
            if mode == "D":
                os.makedirs(dst, exist_ok=True)
                os.chmod(dst, int(perms, 8))
            elif mode in ("o", "m"):
                if mode == "m" and os.path.lexists(dst):
                    continue
                src = os.path.join(files_root, rel)
                os.makedirs(os.path.dirname(dst) or dst, exist_ok=True)
                tmp = dst + ".bromure-seed-tmp"
                shutil.copyfile(src, tmp)
                os.chmod(tmp, int(perms, 8))
                os.replace(tmp, dst)
            elif mode == "d":
                if os.path.lexists(dst):
                    os.unlink(dst)
            elif mode == "p":
                with open(dst, "r", errors="replace") as f:
                    head = f.read(len(arg))
                if arg and head == arg:
                    os.unlink(dst)
            elif mode == "j":
                with open(dst) as f:
                    obj = json.load(f)
                if isinstance(obj, dict) and arg in obj:
                    os.unlink(dst)
        except FileNotFoundError:
            pass
        except Exception:
            log("home", "seed entry failed (%s %s):\n%s"
                % (mode, rel, traceback.format_exc()))
    try:
        _seed_claude_settings()
    except Exception:
        log("home", "claude-settings merge failed:\n" + traceback.format_exc())
    # Pending-question hooks belong to EVERY claude session in this VM, not
    # only the ones a coding task launched. A `claude` the user starts by hand
    # in a terminal asks multiple-choice questions too, and without these hooks
    # nothing writes the pq dump — so a remote reader (the phone especially,
    # where there is no raw terminal to fall back on at a glance) shows the run
    # sitting silent with no question and nothing to answer. Seeded here, after
    # the settings merge, so it survives whatever that rewrites; idempotent, so
    # a VM that later launches a coding task just finds them already in place.
    try:
        _seed_question_hooks()
    except Exception:
        log("home", "question hook seeding failed:\n" + traceback.format_exc())
    # Codex's status hooks likewise belong to a `codex` typed by hand, not
    # only to the tabs agentd opens.
    try:
        if shutil.which("codex") or os.path.isdir(os.path.join(HOME, ".codex")):
            _seed_codex_hooks()
    except Exception:
        log("home", "codex hook seeding failed:\n" + traceback.format_exc())


@_config_locked
def _approve_claude_api_key(suffix):
    """Add `suffix` to customApiKeyResponses.approved in ~/.claude.json —
    Claude Code's own state file, so read-modify-write, everything else
    preserved. Idempotent."""
    path = os.path.join(HOME_MOUNT, ".claude.json")
    cfg = {}
    if os.path.exists(path):
        with open(path) as f:
            obj = json.load(f)
        if isinstance(obj, dict):
            cfg = obj
    resp = cfg.get("customApiKeyResponses")
    resp = resp if isinstance(resp, dict) else {}
    approved = resp.get("approved")
    approved = approved if isinstance(approved, list) else []
    if suffix in approved:
        return
    approved.append(suffix)
    resp["approved"] = approved
    cfg["customApiKeyResponses"] = resp
    _replace_file(path, json.dumps(cfg, indent=2))


# Claude Code permissions.allow rules merged into settings.json (mirrors
# Profile.swift's claudeAlwaysAllowed). The inbox is read-only unprompted.
_CLAUDE_ALWAYS_ALLOWED = ["mcp__delegation", "mcp__display",
                          "Read(~/.bromure/inbox/**)"]
# Seeded by earlier builds, taken back out (claudeRetractedRules).
_CLAUDE_RETRACTED_RULES = ["Edit(~/.bromure/inbox/**)"]
# Merged into permissions.additionalDirectories (claudeInboxDirectory):
# the delegation inbox, where other agents' files land.
_CLAUDE_INBOX_DIR = "~/.bromure/inbox"
# Ends every autoMode.environment entry Bromure writes (ClaudeAutoMode.tag).
_AUTOMODE_TAG = "[managed by Bromure]"


@_config_locked
def _seed_claude_settings():
    """Guest-side twin of the ~/.claude/settings.json logic in
    ProfileStore.populateManagedHome (virtiofs branch) — the one managed
    file that must merge with the guest's CURRENT content instead of being
    overwritten. Inputs come from home-seed/claude-settings.spec.json."""
    spec_path = os.path.join(SEED_DIR, "claude-settings.spec.json")
    if not os.access(spec_path, os.R_OK):
        return
    with open(spec_path) as f:
        spec = json.load(f)
    uses_claude = bool(spec.get("usesClaude"))
    bedrock_env = spec.get("bedrockEnv")

    # Pre-approve the session's ANTHROPIC_API_KEY (its last-20 suffix — the
    # shape Claude Code stores in customApiKeyResponses.approved) so the
    # "use this API key from your environment?" prompt never blocks a first
    # launch or a cloned workspace, whose bogus key differs from the one the
    # base workspace approved.
    suffix = spec.get("approvedApiKeySuffix")
    if suffix:
        try:
            _approve_claude_api_key(suffix)
        except Exception:
            log("home", "claude.json key pre-approve failed:\n"
                + traceback.format_exc())
    # First-run wizard answers (text style, security notes) — see _preonboard.
    if uses_claude:
        try:
            _preonboard_claude()
        except Exception:
            log("home", "claude onboarding seed failed:\n" + traceback.format_exc())

    claude_dir = os.path.join(HOME_MOUNT, ".claude")
    path = os.path.join(claude_dir, "settings.json")

    def _read():
        try:
            with open(path) as f:
                obj = json.load(f)
            return obj if isinstance(obj, dict) else {}
        except (OSError, ValueError):
            return {}

    def _write(obj):
        os.makedirs(claude_dir, exist_ok=True)
        os.chmod(claude_dir, 0o700)
        _replace_file(path, json.dumps(obj, indent=2, sort_keys=True), 0o600)

    if isinstance(bedrock_env, dict):
        # Bedrock on: settings restart from the managed env block (same
        # wholesale rewrite the virtiofs path does), then the usesClaude
        # merge below layers the defaults/hooks back on.
        _write({"env": dict(bedrock_env)})
    else:
        # Bedrock off: drop a previously-managed bedrock settings file.
        existing = _read()
        env = existing.get("env")
        if isinstance(env, dict) and "CLAUDE_CODE_USE_BEDROCK" in env:
            try:
                os.unlink(path)
            except OSError:
                pass

    if not uses_claude:
        return
    settings = _read()
    # The renderer the user "chose" (see _settle_claude_tui): re-seeded here
    # because the Bedrock branch above restarts the file from scratch.
    settings.setdefault("tui", "default")
    perms = settings.get("permissions")
    perms = perms if isinstance(perms, dict) else {}
    # The permission mode: auto on Anthropic's route, bypass on any other
    # (host ClaudePermissionMode); a mode the user chose is kept.
    mode_path = os.path.join(claude_dir, _PERMISSION_MODE_FILE)
    desired = spec.get("claudePermissionMode")
    if desired not in (_MODE_AUTO, _MODE_BYPASS):
        desired = _MODE_AUTO
    mode, mode_owned = _claude_permission_mode(
        perms.get("defaultMode"), _read_permission_mode_record(mode_path), desired)
    if mode is None:
        perms.pop("defaultMode", None)
    else:
        perms["defaultMode"] = mode
    if mode_owned == _MODE_BYPASS:
        # What bypass mode's one-time dialog writes when accepted
        # (_preaccept_yolo does the same).
        settings["skipDangerousModePermissionPrompt"] = True
    # Agent-to-agent traffic is our own MCP to the host; auto mode's
    # guardrails kept blocking it. Merged, never replacing the user's list.
    allow = perms.get("allow")
    allow = allow if isinstance(allow, list) else []
    allow = [r for r in allow if r not in _CLAUDE_RETRACTED_RULES]
    for rule in _CLAUDE_ALWAYS_ALLOWED:
        if rule not in allow:
            allow.append(rule)
    perms["allow"] = allow
    dirs = perms.get("additionalDirectories")
    dirs = dirs if isinstance(dirs, list) else []
    if _CLAUDE_INBOX_DIR not in dirs:
        dirs.append(_CLAUDE_INBOX_DIR)
    perms["additionalDirectories"] = dirs
    settings["permissions"] = perms
    # Auto mode's classifier: what this VM is (the host's ClaudeAutoMode) —
    # Bromure's entries (tagged) replaced, the user's own kept; a list the
    # user never wrote starts from the built-in "$defaults".
    managed = spec.get("autoModeEnvironment")
    if isinstance(managed, list):
        auto = settings.get("autoMode")
        auto = auto if isinstance(auto, dict) else {}
        envl = auto.get("environment")
        envl = list(envl) if isinstance(envl, list) else ["$defaults"]
        envl = [e for e in envl
                if not (isinstance(e, str) and e.endswith(_AUTOMODE_TAG))]
        auto["environment"] = envl + [e for e in managed if isinstance(e, str)]
        settings["autoMode"] = auto
    env = settings.get("env")
    env = env if isinstance(env, dict) else {}
    if env.get("CLAUDE_CODE_DISABLE_MOUSE_CLICKS") == "1":
        env.pop("CLAUDE_CODE_DISABLE_MOUSE_CLICKS", None)
        settings["env"] = env
    # Forced off, not seeded: Claude Code defaults copyOnSelect to true
    # and persists it, and its copy-on-select double-copies against the
    # terminal's own selection copy (host Profile.swift does the same).
    settings["copyOnSelect"] = False
    # Claude Code's built-in /diff plugin opens its own multi-window diff,
    # which fights Bromure's session view: forced off, the user's other
    # plugins kept (host Profile.swift does the same).
    plugins = settings.get("enabledPlugins")
    plugins = plugins if isinstance(plugins, dict) else {}
    plugins["cc-plugin-diff@builtin"] = False
    settings["enabledPlugins"] = plugins
    # /ship and /steward: off when the workspace says so, the user's other
    # skill overrides kept, and a skill the user turned off left off (host
    # ClaudeShip.skillOverrides does the same).
    owned_path = os.path.join(claude_dir, _SHIP_OWNED_FILE)
    ship_owned = None
    ship_reclaimed = None
    if isinstance(spec.get("claudeShip"), bool):
        # The user's re-enable (host Profile.claudeShipReclaimToken), once.
        applied = _read_ship_record(owned_path).get(_SHIP_RECLAIMED_KEY)
        reclaim = spec.get("claudeShipReclaim")
        if not spec["claudeShip"] or not isinstance(reclaim, str) or reclaim == applied:
            reclaim = None
        ship_reclaimed = reclaim or (applied if isinstance(applied, str) else None)
        overrides, ship_owned = _ship_skill_overrides(
            settings.get("skillOverrides"), spec["claudeShip"],
            _read_ship_owned(owned_path), reclaim=reclaim is not None)
        if overrides:
            settings["skillOverrides"] = overrides
        else:
            settings.pop("skillOverrides", None)
    hook = "/home/ubuntu/.bromure/agent-status.sh"

    def _hook_cmd(arg):
        return [{"hooks": [{"type": "command", "command": hook + " " + arg}]}]

    hooks = settings.get("hooks")
    hooks = hooks if isinstance(hooks, dict) else {}

    def _keep_others(key):
        """Entries under `key` that are NOT the managed status hook.

        These four keys used to be ASSIGNED outright. The pending-question
        hooks (_seed_question_hooks) live under PreToolUse/Stop as well, so
        every seed apply silently deleted them — seeded once by a coding task,
        gone by the next boot — and a live AskUserQuestion stopped being
        dumped, leaving the remote readers with a question they could neither
        see nor answer. A user's own hooks were being dropped here too."""
        existing = hooks.get(key)
        if not isinstance(existing, list):
            return []
        return [e for e in existing if hook not in json.dumps(e)]

    hooks["SessionStart"] = _hook_cmd("start") + _keep_others("SessionStart")
    # `policy`: notes about actions the workspace's policy refused (host
    # PolicySteering), handed to Claude as context (host Profile.swift twin).
    hooks["UserPromptSubmit"] = (_hook_cmd("working") + _hook_cmd("policy")
                                 + _keep_others("UserPromptSubmit"))
    hooks["PreToolUse"] = _hook_cmd("working") + _keep_others("PreToolUse")
    hooks["PostToolUse"] = _hook_cmd("policy") + _keep_others("PostToolUse")
    # Stop drains the notes too: one written after the blocked tool's
    # PostToolUse ran would otherwise wait for the next message. One `stop`
    # command (an event's hooks run in parallel): it reports `done` only when
    # no note kept the turn going (host Profile.swift twin).
    hooks["Stop"] = _hook_cmd("stop") + _keep_others("Stop")
    hooks["Notification"] = _hook_cmd("needsInput") + _keep_others("Notification")
    # A refused turn fires StopFailure, not Stop (host Profile.swift twin).
    hooks["StopFailure"] = _hook_cmd("needsInput") + _keep_others("StopFailure")
    settings["hooks"] = hooks
    _write(settings)
    # Recorded once settings.json holds what it describes.
    if ship_owned is not None:
        _write_ship_owned(owned_path, ship_owned, ship_reclaimed)
    _write_permission_mode_record(mode_path, mode_owned)


# The permission mode Bromure seeds for Claude Code, and where it records the
# mode it wrote (host ClaudePermissionMode, the same file): {"mode": <ours>},
# or {"mode": null} once the user chose a mode of their own.
_MODE_AUTO = "auto"
_MODE_BYPASS = "bypassPermissions"
_PERMISSION_MODE_FILE = "bromure-permission-mode.json"
_NO_RECORD = object()


def _read_permission_mode_record(path):
    """What Bromure wrote (None = the user's own mode), or _NO_RECORD for a
    home an earlier build seeded."""
    try:
        with open(path) as f:
            obj = json.load(f)
    except (OSError, ValueError):
        return _NO_RECORD
    if not isinstance(obj, dict):
        return _NO_RECORD
    mode = obj.get("mode")
    return mode if isinstance(mode, str) else None


def _write_permission_mode_record(path, mode):
    try:
        _replace_file(path, json.dumps({"mode": mode}, sort_keys=True), 0o600)
    except OSError as e:
        log("home", "permission-mode record write failed:", e)


def _claude_permission_mode(current, record, desired):
    """(defaultMode, the mode Bromure owns afterwards) — host
    ClaudePermissionMode.reconcile. Bromure's own value (current equal to
    the record, or unset) follows `desired`; any other is the user's and
    stays. With no record (an earlier build's), auto is that build's seed:
    Bromure's, so it follows the route (kept, it stayed auto where the
    classifier can't run and every Bash action asked); any other mode found
    there is the user's."""
    if current is None:
        ours = True
    elif record is _NO_RECORD:
        ours = current == _MODE_AUTO
    else:
        ours = (record is not None and current == record
                and record in (_MODE_AUTO, _MODE_BYPASS))
    return (desired, desired) if ours else (current, None)


# The skills behind /ship and /steward (host ClaudeShip.skills), and where
# Bromure records the skillOverrides entries it wrote itself: skill -> the
# user's value it replaced (None when there was none), a version key, and the
# user's re-enable once applied. Host ClaudeShip.ownedOverridesFile, the same
# file.
_SHIP_SKILLS = ("ship-local", "steward")
_SHIP_OWNED_FILE = "bromure-skill-overrides.json"
_SHIP_RECLAIMED_KEY = "_reclaimed"


def _ship_skill_overrides(existing, allowed, owned, reclaim=False):
    """skillOverrides for the workspace's /ship switch, and the entries
    Bromure owns afterwards (host ClaudeShip.skillOverrides). Off: both
    skills "off", each value replaced remembered. On: only the "off" entries
    Bromure wrote go, the user's earlier value put back. A user's own entry,
    "off" included, is never taken back (CWE-693): turning the switch on must
    not re-enable a skill the user turned off.

    reclaim: the user asked, with the switch on, to turn both skills back on
    in a workspace an earlier build switched off without keeping a record.
    Its "off" entries can't be told from the user's own, so only that
    explicit answer removes them, never an inference (CWE-693)."""
    o = dict(existing) if isinstance(existing, dict) else {}
    owned = dict(owned)
    if reclaim and allowed:
        for skill in _SHIP_SKILLS:
            if skill not in owned and o.get(skill) == "off":
                owned[skill] = None
    mine = {}
    for skill in _SHIP_SKILLS:
        ours = skill in owned and o.get(skill) == "off"
        if allowed:
            if not ours:
                continue
            if owned[skill] is None:
                o.pop(skill, None)
            else:
                o[skill] = owned[skill]
        elif ours:
            mine[skill] = owned[skill]
        elif o.get(skill) != "off":
            mine[skill] = o.get(skill)
            o[skill] = "off"
    return o, mine


def _read_ship_record(path):
    try:
        with open(path) as f:
            obj = json.load(f)
    except (OSError, ValueError):
        return {}
    return obj if isinstance(obj, dict) else {}


def _read_ship_owned(path):
    return {k: v for k, v in _read_ship_record(path).items() if k in _SHIP_SKILLS}


def _write_ship_owned(path, owned, reclaimed=None):
    record = dict(owned)
    record["_version"] = 1
    if reclaimed:
        record[_SHIP_RECLAIMED_KEY] = reclaimed
    _replace_file(path, json.dumps(record, indent=2, sort_keys=True), 0o600)


def _fsck_home_if_needed(dev, info):
    """e2fsck the home image before it is first mounted, only when the
    superblock (`info`, _probe_blockdev's) says a check is warranted: state
    not plain "clean" (covers "not clean" and "clean with errors") or a
    journal left dirty by a hard stop. A clean boot skips e2fsck entirely.
    -y answers every repair prompt yes — there is no operator on a headless
    boot, and an unmountable home is strictly worse than an aggressive
    repair."""
    if _device_mounted(dev):
        return  # device already mounted (crashed-boot retry) — never fsck live
    if not _have_sudo():
        return
    state = info.get("FS_STATE", "")
    features = info.get("FS_FEATURES", "")
    if state == "clean" and "needs_recovery" not in features.split():
        return
    log("home", "fs on %s needs checking (state %r) — running e2fsck -y"
        % (dev, state or "unreadable"))
    p = subprocess.run(["sudo", "e2fsck", "-y", dev],
                       capture_output=True, text=True, errors="replace")
    log("home", "e2fsck done (exit %d): %s"
        % (p.returncode, (p.stdout + p.stderr).strip()[:500]))


def _grow_home_fs(dev, info):
    """The host grows home.img when the workspace's home size goes up
    (at a cold boot — a running VM never sees its disk grow). ext4 grows
    online, so this runs on the mounted filesystem. `info`: the device's
    probe from before the mount (its size, the superblock's block count)."""
    try:
        dev_bytes = int(info.get("DEV_BYTES") or 0)
        count = int(info["FS_BLOCKS"])
        size = int(info["FS_BLOCK_SIZE"])
    except (KeyError, ValueError):
        return
    # Only a real gap (the host grew the image) is worth a resize.
    if dev_bytes - count * size < 64 * 1024 * 1024:
        return
    if not _have_sudo():
        return
    p = subprocess.run(["sudo", "resize2fs", dev], capture_output=True, text=True, errors="replace")
    log("home", "resize2fs %s (exit %d): %s"
        % (dev, p.returncode, (p.stdout + p.stderr).strip()[:300]))


_EARLY_HOME_USED = False


def _early_home_info():
    """The probe bromure-early.service left when it mounted the home (root's
    file in /run), once per agent: an agent restarted later in the session
    re-reads it, and redoing what follows a mount is harmless."""
    global _EARLY_HOME_USED
    if _EARLY_HOME_USED:
        return None
    _EARLY_HOME_USED = True
    try:
        with open(_EARLY_HOME_INFO) as f:
            lines = f.read().splitlines()
    except OSError:
        return None
    info = {}
    for line in lines:
        k, sep, v = line.partition("=")
        if sep:
            info[k.strip()] = v.strip()
    return info if info.get("DEV") else None


def _home_after_mount(dev, info):
    """What follows the home's mount, whoever mounted it: its ownership, its
    growth to the image's size, mkfs's lost+found, the seed."""
    # Each only when needed (a cold boot of a workspace finds them so): a
    # sudo round trip is ~20 ms of the boot.
    try:
        st = os.stat(HOME_MOUNT)
        owned = st.st_uid == os.getuid() and st.st_gid == os.getgid()
        mode_ok = (st.st_mode & 0o7777) == 0o755
    except OSError:
        owned = mode_ok = False
    if not owned:
        _sudo(["chown", "ubuntu:ubuntu", HOME_MOUNT])
    if not mode_ok:
        _sudo(["chmod", "755", HOME_MOUNT])
    _grow_home_fs(dev, info)
    # mkfs scaffolding: lost+found is only e2fsck's relink target, and it
    # reads as clutter in every home listing (ls, the agent, the file
    # browser). rmdir removes it only when empty — after a real fsck
    # repair relinked orphans into it, it stays visible with its contents
    # (exactly when it matters). e2fsck recreates it on demand.
    if os.path.lexists(os.path.join(HOME_MOUNT, "lost+found")):
        _sudo(["rmdir", os.path.join(HOME_MOUNT, "lost+found")])
    apply_home_seed()


def task_home_setup():
    """One-shot (before create_session): make /home/ubuntu real per
    home.mode. Idempotent — a hot-upgrade respawn mid-session sees the
    ext4 already mounted and only freshens the seed."""
    mode = _home_mode()
    if mode not in ("ext4", "migrate"):
        return
    if _home_mounted_fstype() == "ext4":
        early = _early_home_info()
        if early:
            # bromure-early.service mounted it as root: the rest of a
            # mount's work (ownership, growth, the seed) is still ours.
            _home_after_mount(early["DEV"], early)
            log("home", "ext4 home mounted (%s, by the early boot setup)" % early["DEV"])
        else:
            apply_home_seed()
        return
    dev, info = _find_home_device()
    if not dev:
        log("home", "mode=%s but no home device found — home left as-is" % mode)
        return
    if _blockdev_is_blank(info):
        # Formatted only on the device's own word that nothing is there
        # (never because a lookup came back empty).
        log("home", "formatting %s (ext4, label %s)" % (dev, HOME_LABEL))
        if _sudo(["mkfs.ext4", "-q", "-L", HOME_LABEL, dev]).returncode != 0:
            log("home", "mkfs.ext4 failed on %s" % dev)
            return
        info = _probe_blockdev(dev) or {}
    else:
        # Existing home image: a hard-stopped VM can leave the fs dirty or
        # with errors that make the mount below fail (home silently left as
        # the bootstrap share). Repair BEFORE the first mount — the migrate
        # staging mount included.
        _fsck_home_if_needed(dev, info)
    if mode == "migrate":
        # The old home must actually be mounted before we snapshot it —
        # racing fstab here would migrate the base image's empty skeleton.
        for _ in range(60):
            if _home_mounted_fstype() == "virtiofs":
                break
            time.sleep(0.25)
        else:
            log("home", "migrate: virtiofs home never mounted — skipping")
            return
        if not _migrate_home_into(dev):
            return
    # Mount the image OVER whatever /home/ubuntu currently is (the
    # bootstrap share on ext4 boots, the old home on a migrate boot).
    # Stacked mounts are fine — every subsequent open resolves to ext4.
    if _sudo(["mount", "-o", "noatime", dev, HOME_MOUNT]).returncode != 0:
        log("home", "mount %s over %s failed" % (dev, HOME_MOUNT))
        return
    _home_after_mount(dev, info)
    log("home", "ext4 home mounted (%s)" % dev)
    if mode == "migrate":
        _publish_migrate("done", 1, 1)
        try:
            with open(os.path.join(OUTBOX, "home-migrated.txt"), "w") as f:
                f.write("ok\n")
        except OSError:
            pass


def seed_watcher_service():
    """Re-apply the home seed when the host bumps seed.generation (live
    credential/env refresh against an ext4 home the host can't write, and
    restore/clone boots, where the host staged a fresh seed for the resumed
    daemon). Agent launches don't wait for this tick — _ensure_seed_current
    converges synchronously; this loop covers everything else. virtiofs
    homes are written directly by the host and never signal. Baselines
    against the shared applied marker, so a launch-path apply also
    satisfies the watcher."""
    while _RUNNING.is_set():
        cur = _seed_generation()
        if cur and cur != _seed_gen_applied and _home_mode() != "virtiofs":
            try:
                apply_home_seed()
                log("home", "seed re-applied (generation %s)" % cur)
            except Exception:
                log("home", "seed re-apply failed:\n" + traceback.format_exc())
        time.sleep(2)


def task_fstrim():
    """Discard free blocks a little after boot so the host's sparse images
    shrink back (VZ virtio-blk discard → APFS hole punch). Home + root;
    harmless non-zero exit where discard isn't supported."""
    time.sleep(45)
    for mnt in (HOME_MOUNT, "/"):
        _sudo(["fstrim", mnt])
    log("home", "fstrim pass done")


# ─────────────────── §9 Session tasks (one-shot + long-lived) ───────────────
# Ported from xinitrcContent, keep-marked blocks only. Everything X-related
# (xset/xsetroot/openbox/spice/xrandr/LIBGL) is dropped.
DOCKER_PROXY_FRAGMENT = (
    "# Managed by Bromure Agentic Coding — rewritten on every launch.\n"
    "[Service]\n"
    'Environment="HTTP_PROXY=http://127.0.0.1:%d"\n'
    'Environment="HTTPS_PROXY=http://127.0.0.1:%d"\n'
    'Environment="NO_PROXY=localhost,127.0.0.1,::1"\n') % (HTTP_PROXY_TCP_PORT, HTTP_PROXY_TCP_PORT)


def _sudo(args, **kw):
    """subprocess.run(["sudo", *args]) with output silenced.

    Returns a failed CompletedProcess without execing anything once the strict
    sandbox has taken sudo away. See `_have_sudo`: a failed sudo is not free, it
    is a credential gain the sentry correctly reports.
    """
    if not _have_sudo():
        return subprocess.CompletedProcess(args, 1, b"", b"")
    return subprocess.run(["sudo"] + list(args), stdout=_DEVNULL,
                          stderr=_DEVNULL, **kw)


def _primary_nic():
    """The VM's network interface: the first eth*/en* backed by a device
    (not lo, a bridge, a veth or docker's), or ''."""
    try:
        names = sorted(os.listdir("/sys/class/net"))
    except OSError:
        return ""
    for name in names:
        if name.startswith(("eth", "en")) and os.path.exists("/sys/class/net/%s/device" % name):
            return name
    return ""


def _nic_ipv4(nic):
    """`nic`'s IPv4 address, or '' while it has none."""
    try:
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            # SIOCGIFADDR
            raw = fcntl.ioctl(sock.fileno(), 0x8915, struct.pack("256s", nic.encode()[:15]))
        finally:
            sock.close()
        return socket.inet_ntoa(raw[20:24])
    except OSError:
        return ""


def _has_default_route():
    try:
        with open("/proc/net/route") as f:
            return any(len(l.split()) > 2 and l.split()[1] == "00000000" for l in f.readlines()[1:])
    except OSError:
        return False


def _dns_ready():
    """With systemd-resolved's stub as resolv.conf (the image's): resolved is
    answering and knows an upstream server. Any other resolv.conf: as is."""
    try:
        if os.path.realpath("/etc/resolv.conf") != "/run/systemd/resolve/stub-resolv.conf":
            return True
        with open("/run/systemd/resolve/resolv.conf") as f:
            return any(l.startswith("nameserver") for l in f)
    except OSError:
        return False


# ───────────── Boot gates: when the first command may run ─────────────
# The unit starts the agent as early as its share is mounted, so Python's own
# start overlaps the rest of the boot. What a command the host runs may rely
# on is then waited for explicitly, where the old unit ordering and luck of
# timing provided it:
#   - the boot gate (bromure-boot-gate.service: local file systems mounted,
#     /tmp emptied by systemd-tmpfiles) before any boot task runs;
#   - the workspace's shares mounted and the network up (address, default
#     route, DNS) before the shell pool opens.
_BOOT_GATE = "/run/bromure-boot-gate"


def _wait_for(what, ready, timeout, step=0.002):
    """Poll `ready()` until true or `timeout` seconds; logs a wait worth
    knowing about. Returns whether it became ready."""
    t0 = time.monotonic()
    while not ready():
        if time.monotonic() - t0 > timeout:
            log("boot", "%s not ready after %.1fs: going on" % (what, timeout))
            return False
        time.sleep(step)
    waited = time.monotonic() - t0
    if waited >= 0.02:
        log("boot", "waited %.0f ms for %s" % (waited * 1000, what))
    return True


def _wait_boot_gate():
    """Under the early-start unit (it sets BROMURE_AGENTD_EARLY): until the
    boot gate. A restart later in the session finds it there."""
    if os.environ.pop("BROMURE_AGENTD_EARLY", None) != "1":
        return
    _wait_for("the boot gate (local file systems, /tmp)", lambda: os.path.exists(_BOOT_GATE), 10.0)


def _shares_mounted():
    want = [OUTBOX]
    try:
        with open(os.path.join(META, "shares.txt")) as f:
            for line in f:
                idx = line.split(" ", 1)[0].strip()
                if idx.isdigit():
                    want.append("/mnt/bromure-share-" + idx)
    except OSError:
        pass
    mounted = {mp for _, mp, _, _ in _mountinfo()}
    return all(w in mounted for w in want)


def _wait_first_command_gates():
    """Before the shell pool opens: the shares and the network a command
    may use at once. Bounded: a workspace cut off from the network (or a
    share the host didn't attach) still gets its shell."""
    _wait_for("the shares", _shares_mounted, 3.0)
    nic = _primary_nic()
    if nic:
        _wait_for("the network (address, route, DNS)",
                  lambda: bool(_nic_ipv4(nic)) and _has_default_route() and _dns_ready(), 3.0)


def _drop_boot_priority():
    """Back to the default priority, every thread: the unit starts the agent
    at Nice=-15 so its start isn't starved by the rest of the boot, and
    what it runs from here on (the user's shells) must not inherit that."""
    try:
        for tid in os.listdir("/proc/self/task"):
            try:
                if os.getpriority(os.PRIO_PROCESS, int(tid)) < 0:
                    os.setpriority(os.PRIO_PROCESS, int(tid), 0)
            except (OSError, ValueError):
                pass
    except OSError:
        pass


def task_set_mtu():
    """Lower the primary NIC's MTU (VZ NAT reports 1500 but the real path can be
    smaller; PMTUD doesn't always recover). Default 1280, host-overridable via
    /mnt/bromure-meta/mtu."""
    mtu = "1280"
    try:
        with open(os.path.join(META, "mtu")) as f:
            digits = "".join(c for c in f.read() if c.isdigit())
        if digits:
            mtu = digits
    except OSError:
        pass
    if not mtu:
        mtu = "1280"
    # The VM's own NIC, from sysfs: the default route may not be there yet
    # (the agent can run before DHCP has answered).
    nic = _primary_nic()
    if not nic:
        for line in _sys_capture(["ip", "route", "show", "default"], "default route").splitlines():
            if "default" in line:
                parts = line.split()
                if len(parts) >= 5:
                    nic = parts[4]   # awk '/default/ {print $5; exit}'
                break
    if nic:
        # Already so (bromure-early.service set it as root): no sudo.
        if _read_text("/sys/class/net/%s/mtu" % nic) == mtu:
            return
        _sudo(["ip", "link", "set", "dev", nic, "mtu", mtu])
        log("session", "set %s mtu %s" % (nic, mtu))


# Twin of the unit the .bashrc tty1 bootstrap writes (Profile.swift,
# bashrcContent) — keep the two byte-identical. KillMode=process is the
# load-bearing line: the tmux server (and every shell/agent in it) lives in
# this service's cgroup, so with the default control-group kill our
# hot-upgrade exit(0) made systemd SIGTERM the whole session and wait
# TimeoutStopSec (default 90s!) for stragglers — the workspace froze, then
# came back empty. StartLimitIntervalSec=0: a supervisor must respawn
# forever; the default 5-in-10s limit permanently failed the unit (and the
# VM's whole control plane) on a crash loop, even after the host restaged a
# fixed source.
# `python3 -s`: no user site-packages. agentd runs as the workspace user,
# OUTSIDE the sandbox, and the agent can write that user's home: anything it
# drops into ~/.local/lib/python3*/site-packages (a usercustomize.py, a module
# named like one agentd imports) would otherwise run inside agentd at its next
# restart. pip installing into ~/.local by default (the OpenShell engine's
# home packages) makes that path routine, so it is closed here, and
# PYTHONNOUSERSITE does the same for every python agentd starts.
_UNIT_PATH = "/etc/systemd/system/bromure-agentd.service"
_LAUNCHER_PATH = "/usr/local/lib/bromure/agentd-launch.py"
_LAUNCHER_CONTENT = r"""# Managed by Bromure (bromure-agentd's _LAUNCHER_CONTENT, setup.sh): starts
# the guest agent from the meta share with its bytecode cached on this disk.
# Python never caches the script it is started with, and compiling the agent
# is ~50 ms of every boot. Keyed by the source's sha256 and this Python
# (the host restages the file each launch, so not by mtime); on any trouble
# the source is simply compiled, as running it directly would.
#
# The unit starts this in the boot's first moments, at a raised priority, for
# an agent that knows it (it names BROMURE_AGENTD_EARLY). An agent that
# doesn't (an older host staged it) gets here what its own unit gave it: the
# default priority, and a start after basic.target and network.target.
import hashlib, marshal, os, sys
P = "/mnt/bromure-meta/bromure-agentd.py"
CACHE = "/var/cache/bromure-agentd/agentd.bin"
GATE = "/run/bromure-boot-gate"
SYSTEMCTL = "/usr/bin/systemctl"
with open(P, "rb") as f:
    src = f.read()
if b"BROMURE_AGENTD_EARLY" not in src:
    import subprocess, time
    try:
        os.setpriority(os.PRIO_PROCESS, 0, 0)
    except OSError:
        pass
    os.environ.pop("BROMURE_AGENTD_EARLY", None)
    for _ in range(600):
        try:
            if os.path.exists(GATE) and subprocess.run(
                    [SYSTEMCTL, "is-active", "basic.target", "network.target"],
                    stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                    timeout=10).stdout.split() == [b"active", b"active"]:
                break
        except Exception:
            pass
        time.sleep(0.1)
key = (hashlib.sha256(src).hexdigest() + " " + sys.version).encode()
code = None
try:
    with open(CACHE, "rb") as f:
        if f.readline().rstrip(b"\n") == key:
            code = marshal.load(f)
except Exception:
    code = None
if code is None:
    code = compile(src, P, "exec")
    try:
        tmp = CACHE + ".%d" % os.getpid()
        with open(tmp, "wb") as f:
            f.write(key + b"\n")
            marshal.dump(code, f)
        os.replace(tmp, CACHE)
    except Exception:
        pass
main = sys.modules["__main__"]
main.__file__ = P
sys.argv[0] = P
del src, f
exec(code, main.__dict__)
"""
_AGENTD_CACHE_DIR = "/var/cache/bromure-agentd"


# The agent starts as soon as its share is mounted (the mount unit below
# mounts it in the boot's first moments), at a raised priority, so Python's
# start overlaps the rest of the boot instead of queueing behind it; it then
# waits itself for the boot gate before doing anything (_wait_boot_gate),
# and gives the priority back before the shell opens (_drop_boot_priority).
# BROMURE_AGENTD_EARLY tells it this unit started it.
_UNIT_CONTENT = r"""[Unit]
Description=Bromure guest agent daemon
DefaultDependencies=no
Wants=bromure-boot-gate.service bromure-early.service
After=mnt-bromure\x2dmeta.mount systemd-journald.socket
Conflicts=shutdown.target
Before=shutdown.target
StartLimitIntervalSec=0
ConditionPathExists=/mnt/bromure-meta/bromure-agentd.py
[Service]
Type=simple
User=ubuntu
Nice=-15
Environment=BROMURE_AGENTD_EARLY=1
ExecStart=/usr/bin/python3 -s /usr/local/lib/bromure/agentd-launch.py
Restart=always
RestartSec=1
KillMode=process
TimeoutStopSec=5
[Install]
WantedBy=multi-user.target
"""


# What the boot needs root for, done by systemd (no sudo) while the agent
# starts: see the script's own header.
_EARLY_ROOT_PATH = "/usr/local/lib/bromure/early-root.sh"
_EARLY_ROOT_CONTENT = r"""#!/bin/sh
# Managed by Bromure (bromure-agentd's _EARLY_ROOT_CONTENT, setup.sh): what a
# boot needs root for, done once by systemd while the agent is still starting,
# so the agent's own boot needs no sudo (each call ~20 ms this early).
#   - the NIC's MTU, from the meta share (before the link comes up);
#   - the home disk mounted, only in the plain case: ext4 mode, no virtiofs
#     home attached, the disk labelled bromure-home, ext4, clean, its journal
#     replayed. Anything else (blank, dirty, a migration) is the agent's,
#     which formats, repairs and migrates as before. So is the home when
#     the staged agent is one from before this script.
# What it found goes to /run/bromure-early-home for the agent.
M=/mnt/bromure-meta
NL='
'
mtu=1280
if [ -r "$M/mtu" ] && read -r m < "$M/mtu"; then
    case "$m" in ''|*[!0-9]*) ;; *) mtu=$m ;; esac
fi
for n in /sys/class/net/eth* /sys/class/net/en*; do
    [ -e "$n/device" ] || continue
    cur=; read -r cur < "$n/mtu" || true
    [ "$cur" = "$mtu" ] || ip link set dev "${n##*/}" mtu "$mtu" || true
    break
done

mode=; [ -r "$M/home.mode" ] && read -r mode < "$M/home.mode"
[ "$mode" = ext4 ] || exit 0
[ -d "$M/virtiofs-tags" ] && [ ! -e "$M/virtiofs-tags/bromure-home" ] || exit 0
# An agent from before the early start (an older host staged it) expects to
# find the disk unmounted: it checks, mounts and grows it itself.
grep -q -m1 -F BROMURE_AGENTD_EARLY "$M/bromure-agentd.py" 2>/dev/null || exit 0
while read -r _ _ _ _ mp _; do
    [ "$mp" = /home/ubuntu ] && exit 0
done < /proc/self/mountinfo
for b in /sys/block/*; do
    d=${b##*/}
    case "$d" in loop*|ram*|zram*|dm-*|sr*|nbd*|md*|fd*) continue ;; esac
    part=; for p in "$b"/*/partition; do [ -e "$p" ] && part=1; done
    [ -z "$part" ] || continue
    info=$(blkid -p -o export "/dev/$d" 2>/dev/null) || continue
    case "$NL$info$NL" in *"${NL}LABEL=bromure-home$NL"*) ;; *) continue ;; esac
    case "$NL$info$NL" in *"${NL}TYPE=ext4$NL"*) ;; *) exit 0 ;; esac
    fs=$(dumpe2fs -h "/dev/$d" 2>/dev/null | sed -n -e 's/^Filesystem state: */FS_STATE=/p' \
        -e 's/^Filesystem features: */FS_FEATURES=/p' -e 's/^Block count: */FS_BLOCKS=/p' \
        -e 's/^Block size: */FS_BLOCK_SIZE=/p')
    case "$NL$fs$NL" in *"${NL}FS_STATE=clean$NL"*) ;; *) exit 0 ;; esac
    case "$fs" in *needs_recovery*) exit 0 ;; esac
    mount -o noatime "/dev/$d" /home/ubuntu || exit 0
    sectors=0; read -r sectors < "$b/size" || true
    {
        echo "DEV=/dev/$d"
        echo "$info"
        echo "BLKID_RC=0"
        echo "DEV_BYTES=$((sectors * 512))"
        echo "$fs"
    } > /run/bromure-early-home.tmp && mv -f /run/bromure-early-home.tmp /run/bromure-early-home
    exit 0
done
exit 0
"""
_EARLY_UNIT_PATH = "/etc/systemd/system/bromure-early.service"
_EARLY_UNIT_CONTENT = r"""[Unit]
Description=Bromure early boot setup (NIC MTU, the home disk)
DefaultDependencies=no
After=mnt-bromure\x2dmeta.mount
Before=bromure-boot-gate.service shutdown.target
Conflicts=shutdown.target
ConditionPathExists=/mnt/bromure-meta/bromure-agentd.py
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh /usr/local/lib/bromure/early-root.sh
"""
_EARLY_HOME_INFO = "/run/bromure-early-home"

# The vsock transport loaded by systemd-modules-load in the boot's first
# moments: left to udev's coldplug it arrived as late as the agent itself,
# and the shell pool's first connections failed and backed off.
_MODULES_LOAD_PATH = "/etc/modules-load.d/bromure.conf"
_MODULES_LOAD_CONTENT = r"""# Managed by Bromure: the host channel (vsock) the guest agent connects through.
vmw_vsock_virtio_transport
"""

# binfmt_misc mounted by sysinit.target, not on first access: its automount
# was first crossed in the middle of the boot (systemd-binfmt opening it,
# networkd's and resolved's sandboxes walking the mount table) and about one
# boot in ten then sat ~0.8 s with all three blocked in autofs until PID 1
# mounted it -- the network came up that much later. Mounted ahead of them,
# nothing waits. The unit is systemd's own (WantedBy=sysinit.target): this
# is what `systemctl enable` on it makes.
_BINFMT_MOUNT_UNITS = ("/usr/lib/systemd/system/proc-sys-fs-binfmt_misc.mount",
                       "/lib/systemd/system/proc-sys-fs-binfmt_misc.mount")
_BINFMT_MOUNT_WANT = "/etc/systemd/system/sysinit.target.wants/proc-sys-fs-binfmt_misc.mount"


def _binfmt_mount_unit():
    """systemd's binfmt_misc mount unit to enable, or None when it is
    enabled already (or this system has none)."""
    if os.path.lexists(_BINFMT_MOUNT_WANT):
        return None
    for unit in _BINFMT_MOUNT_UNITS:
        if os.path.exists(unit):
            return unit
    return None


# The sessions' end at shutdown: a unit with nothing to start, whose stop
# ends them. After= the mounts they work in, so it's stopped before those.
_END_SESSIONS_PATH = "/usr/local/lib/bromure/end-sessions.sh"
_END_SESSIONS_CONTENT = r"""#!/bin/sh
# Managed by Bromure (bromure-agentd's _END_SESSIONS_CONTENT, setup.sh): at
# shutdown, the agents and terminals end before the home is unmounted.
# They live in the guest agent's cgroup and outlive it on purpose
# (KillMode=process, for its upgrades). Left to systemd's last step, one
# that ignores SIGTERM held it for 90 s: the host cut the VM off first,
# with the home still mounted and its last writes in memory only. Under
# the strict sandbox they run in its supervisor's cgroup instead, whose
# unit isn't ordered against the mounts either.
CGS="/sys/fs/cgroup/system.slice/bromure-agentd.service /sys/fs/cgroup/system.slice/bromure-sandboxd.service/bromure-sandbox"
case "$(systemctl is-system-running 2>/dev/null)" in
    initializing|starting|running|degraded|maintenance) exit 0 ;;
esac
# The guest agent first, or it reports every session as closed.
i=0
while [ $i -lt 20 ]; do
    case "$(systemctl show -p MainPID --value bromure-agentd.service 2>/dev/null)" in ''|0) break ;; esac
    sleep 0.1; i=$((i + 1))
done
alive() {
    for cg in $CGS; do grep -q '^populated 1' "$cg/cgroup.events" 2>/dev/null && return 0; done
    return 1
}
alive || exit 0
for p in $(for cg in $CGS; do find "$cg" -name cgroup.procs -exec cat {} + 2>/dev/null; done); do
    kill -TERM "$p" 2>/dev/null; kill -CONT "$p" 2>/dev/null
done
i=0
while [ $i -lt 30 ] && alive; do sleep 0.1; i=$((i + 1)); done
if alive; then
    echo "bromure: ending what ignored SIGTERM"
    for cg in $CGS; do [ -e "$cg/cgroup.kill" ] && echo 1 > "$cg/cgroup.kill"; done
    i=0
    while [ $i -lt 10 ] && alive; do sleep 0.1; i=$((i + 1)); done
fi
exit 0
"""
_SESSIONS_UNIT_PATH = "/etc/systemd/system/bromure-sessions.service"
_SESSIONS_UNIT_CONTENT = r"""[Unit]
Description=Bromure sessions (ended at shutdown, before the home is unmounted)
DefaultDependencies=no
After=home-ubuntu.mount mnt-bromure\x2doutbox.mount mnt-bromure\x2dshare\x2d1.mount mnt-bromure\x2dshare\x2d2.mount mnt-bromure\x2dshare\x2d3.mount mnt-bromure\x2dshare\x2d4.mount mnt-bromure\x2dshare\x2d5.mount mnt-bromure\x2dshare\x2d6.mount mnt-bromure\x2dshare\x2d7.mount mnt-bromure\x2dshare\x2d8.mount
Conflicts=shutdown.target
Before=shutdown.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStop=/bin/sh /usr/local/lib/bromure/end-sessions.sh
TimeoutStopSec=8
"""


# The boot gate: reached when the local file systems are mounted and
# systemd-tmpfiles has emptied /tmp (what the agent's unit used to be
# ordered after). The agent waits for the file it leaves.
_GATE_UNIT_PATH = "/etc/systemd/system/bromure-boot-gate.service"
_GATE_UNIT_CONTENT = r"""[Unit]
Description=Bromure boot gate (local file systems mounted, /tmp emptied)
DefaultDependencies=no
Wants=bromure-sessions.service
After=local-fs.target systemd-tmpfiles-setup.service bromure-early.service
Conflicts=shutdown.target
Before=shutdown.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/bin/touch /run/bromure-boot-gate
"""

# The meta share's mount, in place of the one systemd generates from
# /etc/fstab (a unit file here wins over a generated one): the same mount
# without the default ordering after local-fs-pre.target, so it is there
# ~80 ms into userspace and the agent can start from it.
_META_MOUNT_UNIT_PATH = "/etc/systemd/system/mnt-bromure\\x2dmeta.mount"
_META_MOUNT_UNIT_CONTENT = r"""[Unit]
Description=Bromure meta share (mounted early: the guest agent starts from it)
DefaultDependencies=no
Conflicts=umount.target
Before=local-fs.target umount.target
[Mount]
What=bromure-meta
Where=/mnt/bromure-meta
Type=virtiofs
Options=ro
"""


def task_heal_agent_stubs():
    """Drop a per-user Claude Code install that is only a stub.

    npm 11.19+ skips install scripts not on `allow-scripts`, and Claude
    Code's self-updater installs into ~/.npm-global with a plain
    `npm install -g`: without its postinstall the package keeps a
    ~500-byte placeholder instead of the native binary ("claude native
    binary not installed"), and that copy shadows the working one baked
    into /usr on PATH. The managed .npmrc now allows the agents' scripts;
    this sweeps a stub left from before, so `claude` falls back to the
    baked copy until the next (now working) update.
    """
    base = os.path.join(HOME, ".npm-global/lib/node_modules/@anthropic-ai/claude-code")
    exe = os.path.join(base, "bin", "claude.exe")
    if not os.path.isfile(exe) or os.path.getsize(exe) >= 1000000:
        return
    shutil.rmtree(base, ignore_errors=True)
    link = os.path.join(HOME, ".npm-global/bin/claude")
    if os.path.islink(link) or os.path.isfile(link):
        os.unlink(link)
    log("agent-stubs", "removed a stub Claude Code install from ~/.npm-global")


def task_apply_hostname():
    """The workspace's hostname, from the meta share (hostname.txt). The
    host-written tty1 .bash_profile used to do this before the agent ran;
    on images that bake the agent's unit (imageVersion >= 201) that file
    is gone with the virtiofs home, and nothing else runs early enough —
    so it lives here too. Idempotent; runs before anything else."""
    want = _read_text(os.path.join(META, "hostname.txt")).split("\n")[0].strip()
    if not want or want == socket.gethostname():
        return
    # /etc/hosts first, so subsequent sudo calls can resolve the new name.
    # No `localhost` on ::1: the guest runs without IPv6 (sysctl), and a
    # tool that tries ::1 first would stall on a dead address.
    hosts = ("127.0.0.1\tlocalhost %s\n127.0.1.1\t%s\n::1\tip6-localhost ip6-loopback\n\n"
             "# Bromure AC: managed at session boot.\n" % (want, want))
    _sudo_write("/etc/hosts", hosts)
    _sudo(["hostname", want])
    _sudo_write("/etc/hostname", want + "\n")
    log("agentd", "hostname -> %s" % want)


# The policy advisor's address, and why it is in /etc/hosts at all.
#
# `http://policy.local` used to be reachable only through the cooperative MITM
# proxy: the guest had HTTP_PROXY set, the proxy recognised the host name, and
# answered it. OpenShell-policy workspaces no longer get proxy env vars -- which
# is deliberate, matches OpenShell (its own no_proxy test asserts they are
# absent), and is what the strict sandbox already did -- so that route is gone.
#
# The host now intercepts transparently: it always diverts 192.0.2.254:80 into
# the MITM, which answers `Host: policy.local` itself. TEST-NET-1 is reserved for
# documentation and is never routed, so a workspace that somehow escapes the
# diversion fails closed rather than reaching a stranger.
#
# All the guest has to do is make the name resolve. The address is read from the
# spec when the host stages it, so the two sides cannot drift; the constants are
# the fallback for a host that has not started staging it yet.
ADVISOR_HOST_DEFAULT = "policy.local"
ADVISOR_ADDRESS_DEFAULT = "192.0.2.254"

# Only lines carrying this marker are ours to rewrite or remove. /etc/hosts is
# how the machine resolves its own name; a clever rewrite that drops a line it
# did not understand is a machine that cannot sudo.
ADVISOR_HOSTS_MARKER = "# bromure-openshell-advisor"

# Overridable for tests, and not optionally: an earlier test in this project
# applied the strict revocation to the real /etc and took this machine's sudo
# with it. A test that edits the real /etc/hosts is a test that can stop the
# machine resolving its own name.
HOSTS_FILE = os.environ.get("BROMURE_HOSTS_FILE", "/etc/hosts")


# The host's explicit signal that this workspace has an advisor, independent of
# whether it has a sandbox spec. A policy with nothing but network rules gets no
# `openshell-sandbox.json` -- correctly, there is nothing for a supervisor to
# enforce -- but it is still an OpenShell-policy workspace and the advisor still
# serves it. Keying the mapping off the spec left exactly those workspaces unable
# to reach `policy.local`.
ADVISOR_CONFIG = os.path.join(META, "advisor.json")


def _advisor_identity():
    """(host, address, wanted) for the policy advisor.

    `wanted` is the trigger and comes from EITHER source, which is deliberate:
    `advisor.json` is the host's new explicit signal, and the spec's `advisor`
    block is what an already-deployed host stages. The guest and the host ship
    separately, so accepting both means neither ordering breaks a workspace that
    works today. When the host has fully moved over, the spec block simply stops
    appearing and nothing here needs to change.

    `advisor.json` wins on the values when both are present: it is the more
    specific statement.
    """
    host, address = ADVISOR_HOST_DEFAULT, ADVISOR_ADDRESS_DEFAULT
    wanted = False
    for source, key in ((ADVISOR_CONFIG, None), (OPENSHELL_SPEC, "advisor")):
        try:
            with open(source) as handle:
                data = json.load(handle)
        except (OSError, ValueError):
            continue
        block = data if key is None else data.get(key)
        if not isinstance(block, dict):
            continue
        wanted = True
        if isinstance(block.get("host"), str) and block["host"].strip():
            host = block["host"].strip()
        if isinstance(block.get("address"), str) and block["address"].strip():
            address = block["address"].strip()
        break
    return host, address, wanted


def task_openshell_advisor_host():
    """Make `policy.local` resolve. Idempotent, and run on every boot.

    Ordering matters twice over:

    * **after `task_apply_hostname`**, which rewrites /etc/hosts wholesale when
      the hostname changes and would drop this line;
    * **before the strict revocation**, because after it there is no sudo and
      /etc is read-only to us.

    It converges in both directions: the line is added when the host says this
    workspace has an advisor -- `advisor.json`, or the spec's `advisor` block --
    and removed when neither is there, so a workspace that stops using one does
    not keep a stale mapping. That discipline is the lesson from the strict
    revocation, which used to leave state on disk that outlived its cause.
    """
    host, address, wanted = _advisor_identity()
    want = "%s\t%s\t%s\n" % (address, host, ADVISOR_HOSTS_MARKER)
    try:
        with open(HOSTS_FILE) as handle:
            lines = handle.readlines()
    except OSError as e:
        log("agentd", "advisor host: cannot read %s: %s" % (HOSTS_FILE, e))
        return
    kept = [line for line in lines if ADVISOR_HOSTS_MARKER not in line]
    desired = kept + ([want] if wanted else [])
    if desired == lines:
        return                      # already exactly right; touch nothing
    # `sudo tee` truncates in place, so the inode survives -- which matters,
    # because the sandbox's Landlock rule for /etc/hosts is keyed to it.
    if _sudo_write(HOSTS_FILE, "".join(desired)):
        log("agentd", "advisor host: %s -> %s" % (host, address)
            if wanted else "advisor host: mapping removed")
    else:
        log("agentd", "advisor host: could not update /etc/hosts")


# Optional virtiofs slots in the base image's fstab (setup.sh). The host only
# attaches the tags a workspace uses, and systemd logs a red "FAILED to mount"
# for every `nofail` slot whose tag is absent — on every boot. The host lists
# the tags it attached as empty files under META/virtiofs-tags/; a drop-in per
# slot skips the mount when its tag isn't there. Triggering conditions (`|`):
# the mount also runs when the marker dir is missing altogether (an older host
# that doesn't write markers), so a stale drop-in can never hide a share.
_MOUNT_SLOTS = [("bromure-home", "home-ubuntu.mount")] + [
    ("share-%d" % i, "mnt-bromure\\x2dshare\\x2d%d.mount" % i) for i in range(1, 9)]
_MOUNT_DROPIN_NAME = "bromure-attached.conf"


def _mount_condition_dropin(tag):
    markers = os.path.join(META, "virtiofs-tags")
    return ("# Bromure AC: managed by bromure-agentd (skip the mount when the\n"
            "# host didn't attach this virtiofs tag).\n"
            "[Unit]\n"
            "RequiresMountsFor=%s\n"
            "ConditionPathExists=|%s\n"
            "ConditionPathExists=|!%s\n" % (META, os.path.join(markers, tag), markers))


_EFI_FSTAB_OPTIONS = ("nofail", "x-systemd.automount")


def _fstab_efi_lazy(text):
    """`text` (/etc/fstab) with the /boot/efi entry mounted on first access
    (x-systemd.automount, nofail) instead of at every boot, or None when it
    is so already (or there is no entry).

    Nothing at runtime needs it (Firecracker boots the kernel directly; on
    macOS the firmware reads the partition itself), yet mounting it at boot
    cost every boot its fsck -- and after a stop that didn't unmount it
    cleanly, a full check of the FAT that held the VM's one disk queue for
    ~0.8 s while everything else waited. A grub or kernel update still finds
    it: the first access mounts it."""
    lines = text.split("\n")
    for i, line in enumerate(lines):
        f = line.split()
        if len(f) >= 4 and not f[0].startswith("#") and f[1] == "/boot/efi":
            opts = f[3].split(",")
            missing = [o for o in _EFI_FSTAB_OPTIONS if o not in opts]
            if not missing:
                return None
            f[3] = ",".join(opts + missing)
            lines[i] = "\t".join(f)
            return "\n".join(lines)
    return None


def task_mount_conditions():
    """Install the per-slot ConditionPathExists drop-ins (see _MOUNT_SLOTS).
    Takes effect from the next boot; idempotent (writes only on change)."""
    if not os.path.isdir(os.path.join(META, "virtiofs-tags")):
        return   # host predates the markers — leave the units alone
    changed = False
    for tag, unit in _MOUNT_SLOTS:
        path = "/etc/systemd/system/%s.d/%s" % (unit, _MOUNT_DROPIN_NAME)
        want = _mount_condition_dropin(tag)
        if _read_text(path) == want.strip():
            continue
        _sudo(["mkdir", "-p", os.path.dirname(path)])
        if _sudo_write(path, want):
            changed = True
    try:
        with open("/etc/fstab") as f:
            fstab = f.read()
    except OSError:
        fstab = ""
    want_fstab = _fstab_efi_lazy(fstab) if fstab else None
    if want_fstab is not None and _sudo_write_durable("/etc/fstab", want_fstab):
        changed = True
        log("agentd", "/boot/efi is now mounted on first access, not at boot")
    if changed:
        _sudo(["systemctl", "daemon-reload"])
        log("agentd", "virtiofs mount conditions installed")


def _read_exact(path):
    try:
        with open(path) as f:
            return f.read()
    except OSError:
        return None


def _install_agentd_launcher():
    """The launcher the unit starts (_LAUNCHER_CONTENT) and the cache
    directory it writes, owned by the agent's user. True when both are in
    place."""
    if not os.path.isdir(_AGENTD_CACHE_DIR) or os.stat(_AGENTD_CACHE_DIR).st_uid != os.getuid():
        _sudo(["install", "-d", "-m", "0755", "-o", "ubuntu", "-g", "ubuntu", _AGENTD_CACHE_DIR])
    if not os.path.isdir(os.path.dirname(_LAUNCHER_PATH)):
        _sudo(["mkdir", "-p", os.path.dirname(_LAUNCHER_PATH)])
    return _sudo_write_durable(_LAUNCHER_PATH, _LAUNCHER_CONTENT, mode="0644")


def task_fix_systemd_unit():
    """Converge an already-installed unit to _UNIT_CONTENT (existing images
    booted with the old control-group-kill unit; the .bashrc bootstrap only
    writes the unit when the file is missing). daemon-reload only — never
    restart the service from inside itself; the reloaded KillMode applies to
    the next stop, i.e. the next hot-upgrade exit."""
    try:
        with open(_UNIT_PATH) as f:
            current = f.read()
    except OSError:
        return   # not installed (dev run) — the tty1 bootstrap owns creation
    # Exactly _UNIT_CONTENT: an older unit waits for basic.target and
    # network.target (DefaultDependencies), i.e. behind systemd-binfmt and
    # systemd-resolved, ~1 s of boot the agent doesn't need.
    # The launcher (and its cache directory, the agent's to write) first:
    # the unit names it.
    if not _install_agentd_launcher():
        return
    # The gate and the early mount BEFORE the unit that relies on them: a
    # stop between two writes must never leave the new unit without its gate.
    changed = False
    for path, text, mode in ((_MODULES_LOAD_PATH, _MODULES_LOAD_CONTENT, "0644"),
                             (_EARLY_ROOT_PATH, _EARLY_ROOT_CONTENT, "0755"),
                             (_EARLY_UNIT_PATH, _EARLY_UNIT_CONTENT, "0644"),
                             (_END_SESSIONS_PATH, _END_SESSIONS_CONTENT, "0755"),
                             (_SESSIONS_UNIT_PATH, _SESSIONS_UNIT_CONTENT, "0644"),
                             (_GATE_UNIT_PATH, _GATE_UNIT_CONTENT, "0644"),
                             (_META_MOUNT_UNIT_PATH, _META_MOUNT_UNIT_CONTENT, "0644")):
        if _read_exact(path) != text:
            if not _sudo_write_durable(path, text, mode=mode):
                return
            changed = True
    binfmt = _binfmt_mount_unit()
    if binfmt:
        _sudo(["mkdir", "-p", os.path.dirname(_BINFMT_MOUNT_WANT)])
        if _sudo(["ln", "-sfn", binfmt, _BINFMT_MOUNT_WANT]).returncode == 0:
            changed = True
    if current != _UNIT_CONTENT:
        if not _sudo_write_durable(_UNIT_PATH, _UNIT_CONTENT):
            return
        changed = True
    if not changed:
        return
    _sudo(["systemctl", "daemon-reload"])
    # This boot's stop too: the gate that wants it has long started.
    _sudo(["systemctl", "start", "--no-block", os.path.basename(_SESSIONS_UNIT_PATH)])
    log("session", "systemd units upgraded (agent started early behind the boot gate)")


# The guest's URL relay (setup.sh installs it; `xdg-open` is a link to it and
# $BROWSER names it): the same script, kept in step on images built before
# it wrote to the outbox's `urls/` folder. Under an OpenShell filesystem
# policy that folder is the only part of the outbox a sandboxed agent may
# write, and without it no agent could open a URL on the Mac (a sign-in
# page included).
_BROMURE_OPEN_PATH = "/usr/local/bin/bromure-open"
_BROMURE_OPEN = """#!/bin/sh
# Usage: bromure-open <URL>
# Sends the URL to the macOS host's default browser via the outbox share.
URL="$1"
[ -z "$URL" ] && exit 1
OUTBOX=/mnt/bromure-outbox
if [ ! -d "$OUTBOX" ]; then
    echo "bromure-open: outbox share not mounted; cannot relay $URL" >&2
    exit 2
fi
# The relay's own folder when the host made one: a sandboxed agent may
# write there and nowhere else in the outbox.
DIR="$OUTBOX/urls"
[ -d "$DIR" ] || DIR="$OUTBOX"
# Unique filename per call so concurrent opens don't collide.
F="$DIR/url-$(date +%s)-$$-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \\n').txt"
if ! { printf '%s\\n' "$URL" > "$F"; } 2>/dev/null; then
    echo "bromure-open: cannot write $DIR to relay $URL (a sandboxed agent may write only $OUTBOX/urls, which the host creates)" >&2
    exit 2
fi
"""


def task_bromure_open():
    """Converge /usr/local/bin/bromure-open to _BROMURE_OPEN (before the
    strict sandbox takes sudo away)."""
    try:
        with open(_BROMURE_OPEN_PATH) as f:
            if f.read() == _BROMURE_OPEN:
                return
    except OSError:
        return   # not installed (dev run): setup.sh owns creation
    if not _have_sudo():
        return
    # The content goes to root on stdin, into root's own folder, then into
    # place: never through /tmp, which a sandboxed agent can write (a file
    # it planted there would be what root installed).
    staged = _BROMURE_OPEN_PATH + ".new"
    try:
        subprocess.run(["sudo", "sh", "-c",
                        'umask 022 && cat > "$1" && chmod 755 "$1" && mv -f "$1" "$2"',
                        "sh", staged, _BROMURE_OPEN_PATH],
                       input=_BROMURE_OPEN, text=True, stdout=_DEVNULL, stderr=_DEVNULL,
                       check=True, timeout=30)
    except Exception as e:
        log("session", "bromure-open: could not upgrade it: %s" % e)
        return
    log("session", "bromure-open upgraded (relays through the outbox's urls/ folder)")


def _sudo_write_durable(path, content, mode="0644"):
    """Replace `path` (root's) with `content` so that a crash at any point
    leaves the old file or the new one, never an empty one: written beside
    it, fsynced, renamed over it, the directory fsynced. For what a boot
    can't do without (the agent's own unit, /etc/fstab): a stop that kills
    the VM right after a plain write (`install`, `tee`) left ext4 with a
    zero-length unit, and the next boot no agent at all. Nothing to do when
    it's already so. Returns success."""
    try:
        st = os.stat(path)
        if (st.st_mode & 0o7777) == int(mode, 8):
            with open(path) as f:
                if f.read() == content:
                    return True
    except (OSError, ValueError):
        pass
    staged = path + ".bromure-new"
    try:
        subprocess.run(["sudo", "sh", "-c",
                        'umask 022 && cat > "$1" && chmod "$3" "$1" && sync "$1" '
                        '&& mv -f "$1" "$2" && sync "$(dirname "$2")"',
                        "sh", staged, path, mode],
                       input=content, text=True, stdout=_DEVNULL, stderr=_DEVNULL,
                       check=True, timeout=30)
        return True
    except Exception as e:
        log("session", "could not write %s: %s" % (path, e))
        return False


def _sudo_write(path, content, mode="0644"):
    """Write `content` to `path` as root (tee), then chmod. Returns success.
    Nothing to do when it's already so (the system disk persists across
    boots): two sudo round trips saved per file, every boot."""
    try:
        st = os.stat(path)
        if (st.st_mode & 0o7777) == int(mode, 8):
            with open(path) as f:
                if f.read() == content:
                    return True
    except (OSError, ValueError):
        pass
    try:
        subprocess.run(["sudo", "tee", path], input=content, text=True,
                       stdout=_DEVNULL, stderr=_DEVNULL, check=True)
        _sudo(["chmod", mode, path])
        return True
    except Exception:
        return False


# CA-trust env delivered to processes that never source the interactive
# proxy.env. Value paths exist after `update-ca-certificates` + the raw-PEM
# install in task_install_ca.
_CA_TRUST_ENV = {
    "NODE_EXTRA_CA_CERTS": "/etc/ssl/certs/bromure-ca.pem",
    "REQUESTS_CA_BUNDLE": "/etc/ssl/certs/ca-certificates.crt",
    "SSL_CERT_FILE": "/etc/ssl/certs/ca-certificates.crt",
    "SSL_CERT_DIR": "/etc/ssl/certs",
    "CARGO_HTTP_CAINFO": "/etc/ssl/certs/ca-certificates.crt",
    "GIT_SSL_CAINFO": "/etc/ssl/certs/ca-certificates.crt",
    "PIP_CERT": "/etc/ssl/certs/ca-certificates.crt",
    "CURL_CA_BUNDLE": "/etc/ssl/certs/ca-certificates.crt",
    "DENO_CERT": "/etc/ssl/certs/ca-certificates.crt",
    "AWS_CA_BUNDLE": "/etc/ssl/certs/ca-certificates.crt",
    "CLOUDSDK_CORE_CUSTOM_CA_CERTS_FILE": "/etc/ssl/certs/ca-certificates.crt",
    "GRPC_DEFAULT_SSL_ROOTS_FILE_PATH": "/etc/ssl/certs/ca-certificates.crt",
}


def _merge_etc_environment(env):
    """Idempotently write a marked KEY=VALUE block into /etc/environment (read by
    PAM for non-interactive/login sessions: ssh host cmd, cron). Replaces any
    prior Bromure block so re-runs never duplicate."""
    begin, end = "# >>> bromure ca env >>>", "# <<< bromure ca env <<<"
    cur = ""
    try:
        if os.path.isfile("/etc/environment"):
            with open("/etc/environment") as f:
                cur = f.read()
    except Exception:
        cur = ""
    if begin in cur and end in cur:
        cur = cur.split(begin)[0].rstrip("\n") + "\n" + cur.split(end, 1)[1].lstrip("\n")
    block = "\n".join(f"{k}={v}" for k, v in env.items())
    new = cur.rstrip("\n") + f"\n{begin}\n{block}\n{end}\n"
    _sudo_write("/etc/environment", new.lstrip("\n"))


# Idempotent sync that folds the MITM CA into Java's trust store. Runs at
# session setup AND from an apt DPkg hook, so it can be installed while no JVM
# exists and "wait": the moment a Java app pulls in a JRE/JDK, the hook re-runs
# and the CA lands in Java's keystore — no session restart, no baked-in Java.
#
# Why this shape (learned the hard way):
#  - Java's PKCS12 KeyStore silently DROPS openssl's plain cert bags (they lack
#    the Oracle trusted-cert bag attribute), so an openssl-built truststore
#    loads as 0 entries — useless. keytool is the only reliable way to write a
#    Java truststore, and it needs a JVM. Hence: wait for Java, then keytool.
#  - `update-ca-certificates` folds our CA into the shared java keystore only
#    the FIRST time its ca-certificates-java hook sees the cert; it won't
#    re-add after a delete, so it's not a reliable heal. keytool -importcert is.
_JAVA_CA_SYNC_PATH = "/usr/local/sbin/bromure-java-ca-sync"
_JAVA_CA_SYNC = r"""#!/bin/sh
# Generated by Bromure AC. Fold the MITM CA into Java's trust store. No-op until
# a JVM (keytool) is installed. Idempotent.
command -v keytool >/dev/null 2>&1 || exit 0
pem=/etc/ssl/certs/bromure-ca.pem
[ -r "$pem" ] || exit 0

# 1. Shared system Java keystore: apt/.deb JREs & JDKs read it through the
#    ca-certificates-java symlink at $JAVA_HOME/lib/security/cacerts.
if ! keytool -list -cacerts -storepass changeit -alias bromure-ca >/dev/null 2>&1; then
    keytool -importcert -cacerts -storepass changeit -noprompt -trustcacerts \
        -alias bromure-ca -file "$pem" >/dev/null 2>&1 || true
fi

# 2. A Java app that ships its OWN cacerts (bundled JRE / downloaded JDK) can't
#    be edited in place — point it at the shared keystore (now carrying our CA
#    plus the public roots) via JAVA_TOOL_OPTIONS. Only once that keystore
#    exists, so no JVM is ever sent at a missing trustStore.
shared=/etc/ssl/certs/java/cacerts
dropin=/etc/profile.d/bromure-java.sh
if [ -r "$shared" ]; then
    cat > "$dropin" <<EOF
# Generated by Bromure AC.
export JAVA_TOOL_OPTIONS="-Djavax.net.ssl.trustStore=$shared -Djavax.net.ssl.trustStorePassword=changeit"
EOF
fi
exit 0
"""

_JAVA_CA_APT_HOOK_PATH = "/etc/apt/apt.conf.d/99-bromure-java-ca"
_JAVA_CA_APT_HOOK = (
    "// Generated by Bromure AC: re-fold the MITM CA into Java's trust store\n"
    "// after any package op, so installing a JRE/JDK trusts the proxy at once.\n"
    'DPkg::Post-Invoke { "' + _JAVA_CA_SYNC_PATH + ' >/dev/null 2>&1 || true"; };\n'
)


# MITM CA trust for docker containers (and every `docker build` step).
#
# A container sees its image's trust store, not the VM's, so TLS through the
# MITM proxy failed in containers out of the box. Docker's `default-runtime`
# isn't enough: `docker build` (BuildKit) runs its RUN steps by calling runc
# itself. Every path -- containerd's shim (`runc create --bundle ...`) and
# BuildKit (`runc run --bundle .../buildkit/executor/...`) -- finds runc by
# name on its PATH, which lists /usr/local/sbin first: a wrapper there sees
# every container, with no daemon config and no restart.
#
# The wrapper runs `bromure-runc-ca` for create/run/exec, then the real runc.
# The helper edits the OCI spec before runc reads it:
#  - create/run: a CA bundle (the image's own roots + the proxy CA; the VM's
#    roots when the image has none -- the image's paths resolved within its
#    rootfs only) and the raw CA, bind-mounted read-only at /dev/bromure-ca/
#    (the container's own /dev tmpfs: nothing lands in a built image's
#    layers), the CA variables the image or the user didn't set, and an
#    `io.bromure.ca=1` annotation;
#  - exec (docker exec, healthchecks): the same variables, for a container
#    carrying the annotation.
# It never mounts over the image's own store (a later update-ca-certificates
# would fail on it: "device busy"), so what reads only the system store
# (apt over HTTPS, Java) inside a container doesn't trust the CA. Errors go to
# /run/bromure-runc-ca.log and never block a container.
_RUNC_WRAPPER_PATH = "/usr/local/sbin/runc"
_RUNC_CA_HELPER_PATH = "/usr/local/libexec/bromure-runc-ca"
_RUNC_WRAPPER = r"""#!/bin/sh
# Generated by Bromure AC: the MITM CA for containers (bromure-runc-ca), then
# the real runc. Never in the way: the helper's failure is ignored.
real=/usr/sbin/runc
[ -x "$real" ] || real=/usr/bin/runc
for a in "$@"; do
    case "$a" in
        create|run|exec)
            [ -x /usr/bin/python3 ] && [ -r /usr/local/libexec/bromure-runc-ca ] &&
                /usr/bin/python3 -I /usr/local/libexec/bromure-runc-ca "$@" </dev/null >/dev/null 2>&1
            break ;;
    esac
done
exec "$real" "$@"
"""
_RUNC_CA_HELPER = r'''# Generated by Bromure AC -- see bromure-agentd.py (_RUNC_CA_HELPER).
import json, os, subprocess, sys, time

CA_PEM = os.environ.get("BROMURE_CA_PEM") or "/etc/ssl/certs/bromure-ca.pem"
VM_ROOTS = os.environ.get("BROMURE_VM_ROOTS") or "/etc/ssl/certs/ca-certificates.crt"
REAL_RUNC = os.environ.get("BROMURE_REAL_RUNC") or (
    "/usr/sbin/runc" if os.access("/usr/sbin/runc", os.X_OK) else "/usr/bin/runc")
LOG = os.environ.get("BROMURE_RUNC_CA_LOG") or "/run/bromure-runc-ca.log"
MOUNT = "/dev/bromure-ca"
ANNOTATION = "io.bromure.ca"
BUNDLE_FILE, CA_FILE = "ca-certificates.crt", "bromure-ca.pem"
ENV_BUNDLE = ("SSL_CERT_FILE", "CURL_CA_BUNDLE", "REQUESTS_CA_BUNDLE", "PIP_CERT",
              "GIT_SSL_CAINFO", "CARGO_HTTP_CAINFO", "AWS_CA_BUNDLE", "DENO_CERT",
              "CLOUDSDK_CORE_CUSTOM_CA_CERTS_FILE", "GRPC_DEFAULT_SSL_ROOTS_FILE_PATH")
# An image's own trust store, wherever its distribution keeps it.
IMAGE_STORES = ("etc/ssl/certs/ca-certificates.crt", "etc/pki/tls/certs/ca-bundle.crt",
                "etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem", "etc/ssl/ca-bundle.pem",
                "etc/ssl/cert.pem")
MAX_STORE = 8 << 20
GLOBAL_VALUED = {"--root", "--log", "--log-format", "--criu", "--rootless"}


def log(msg):
    try:
        with open(LOG, "a") as f:
            f.write("%s %s\n" % (time.strftime("%Y-%m-%dT%H:%M:%S"), msg))
    except OSError:
        pass


def parse(argv):
    """(global options, subcommand, its arguments)."""
    glob, i = {}, 0
    while i < len(argv):
        a = argv[i]
        if not a.startswith("-"):
            return glob, a, argv[i + 1:]
        name, eq, val = a.partition("=")
        if name in GLOBAL_VALUED and not eq:
            val = argv[i + 1] if i + 1 < len(argv) else ""
            i += 1
        glob[name] = val
        i += 1
    return glob, None, []


def option(args, names):
    """A subcommand option's value (`--bundle X`, `-b X`, `--bundle=X`)."""
    for i, a in enumerate(args):
        name, eq, val = a.partition("=")
        if name in names:
            return val if eq else (args[i + 1] if i + 1 < len(args) else None)
    return None


def env_vars(present):
    """The CA variables not already set (`present`: names set)."""
    wanted = {k: MOUNT + "/" + BUNDLE_FILE for k in ENV_BUNDLE}
    wanted["NODE_EXTRA_CA_CERTS"] = MOUNT + "/" + CA_FILE
    return ["%s=%s" % (k, v) for k, v in wanted.items() if k not in present]


def names(env):
    return {e.split("=", 1)[0] for e in env or []}


def resolve_in(root, rel):
    """`rel` inside `root`, its symlinks followed within `root` only (an
    absolute link is taken from `root`, `..` stops there): never a path
    outside the image. None when it isn't a regular file."""
    parts, done, hops = [p for p in rel.split("/") if p], [], 0
    while parts:
        p = parts.pop(0)
        if p == ".":
            continue
        if p == "..":
            if done:
                done.pop()
            continue
        here = os.path.join(root, *done, p)
        if os.path.islink(here):
            hops += 1
            if hops > 40:
                return None
            target = os.readlink(here)
            if target.startswith("/"):
                done = []
            parts = [q for q in target.split("/") if q] + parts
            continue
        done.append(p)
    path = os.path.join(root, *done)
    return path if os.path.isfile(path) and not os.path.islink(path) else None


def read_capped(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    try:
        return os.read(fd, MAX_STORE).decode("utf-8", "replace")
    finally:
        os.close(fd)


def ca_bundle(rootfs, ca):
    """The image's own roots plus the CA (the VM's roots when the image has none)."""
    roots = ""
    for rel in IMAGE_STORES:
        path = resolve_in(rootfs, rel)
        if path:
            roots = read_capped(path)
            if roots.strip():
                break
    if not roots.strip():
        try:
            roots = read_capped(VM_ROOTS)
        except OSError:
            roots = ""
    if ca.strip() in roots:
        return roots
    return roots.rstrip("\n") + ("\n" if roots.strip() else "") + ca.strip() + "\n"


def write(path, text, mode):
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        f.write(text)
    os.chmod(tmp, mode)
    os.replace(tmp, path)


def has_dev_tmpfs(spec):
    return any(m.get("destination") == "/dev" and m.get("type") == "tmpfs"
               for m in spec.get("mounts") or [])


def on_create(args):
    bundle = option(args, ("--bundle", "-b")) or os.getcwd()
    config = os.path.join(bundle, "config.json")
    with open(config) as f:
        spec = json.load(f)
    if (spec.get("annotations") or {}).get(ANNOTATION) == "1":
        return
    process = spec.get("process")
    if not isinstance(process, dict) or not has_dev_tmpfs(spec):
        return  # no process to give it to, or a /dev that isn't the container's own
    if any(m.get("destination") == MOUNT for m in spec.get("mounts") or []):
        return
    try:
        with open(CA_PEM) as f:
            ca = f.read()
    except OSError:
        return  # no proxy CA in this VM
    if "BEGIN CERTIFICATE" not in ca:
        return
    rootfs = (spec.get("root") or {}).get("path") or "rootfs"
    if not rootfs.startswith("/"):
        rootfs = os.path.join(bundle, rootfs)
    out = os.path.join(bundle, "bromure-ca")
    os.makedirs(out, mode=0o755, exist_ok=True)
    write(os.path.join(out, BUNDLE_FILE), ca_bundle(rootfs, ca), 0o644)
    write(os.path.join(out, CA_FILE), ca.strip() + "\n", 0o644)
    spec.setdefault("mounts", []).append({
        "destination": MOUNT, "type": "bind", "source": out,
        "options": ["rbind", "ro", "nosuid", "nodev", "noexec"]})
    process["env"] = list(process.get("env") or []) + env_vars(names(process.get("env")))
    spec.setdefault("annotations", {})[ANNOTATION] = "1"
    write(config, json.dumps(spec), os.stat(config).st_mode & 0o7777)


def on_exec(glob, args):
    proc_file = option(args, ("--process", "-p"))
    if not proc_file or not args:
        return
    cid = args[-1]
    cmd = [REAL_RUNC] + (["--root", glob["--root"]] if glob.get("--root") else []) + ["state", cid]
    state = json.loads(subprocess.run(cmd, capture_output=True, text=True, timeout=10,
                                      check=True).stdout)
    annotations = state.get("annotations") or {}
    if not annotations and state.get("bundle"):
        with open(os.path.join(state["bundle"], "config.json")) as f:
            annotations = json.load(f).get("annotations") or {}
    if annotations.get(ANNOTATION) != "1":
        return
    with open(proc_file) as f:
        process = json.load(f)
    add = env_vars(names(process.get("env")))
    if add:
        process["env"] = list(process.get("env") or []) + add
        write(proc_file, json.dumps(process), os.stat(proc_file).st_mode & 0o7777)


def main(argv):
    glob, cmd, args = parse(argv)
    if cmd in ("create", "run"):
        on_create(args)
    elif cmd == "exec":
        on_exec(glob, args)


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except Exception as e:
        log("%s: %s: %s" % (" ".join(sys.argv[1:3]), type(e).__name__, e))
    sys.exit(0)
'''


def _install_file_atomic(path, content, mode="755"):
    """Put `content` at `path` (root's, `mode`) by a rename, so a reader --
    a container's runc starting right now -- sees the old file or the new
    one, never a half-written one. Nothing to do when it's already there."""
    try:
        with open(path) as f:
            if f.read() == content:
                return True
    except OSError:
        pass
    staged = path + ".bromure-new"
    try:
        subprocess.run(["sudo", "sh", "-c",
                        'umask 022 && mkdir -p "$(dirname "$2")" && cat > "$1" '
                        '&& chmod "$3" "$1" && mv -f "$1" "$2"',
                        "sh", staged, path, mode],
                       input=content, text=True, stdout=_DEVNULL, stderr=_DEVNULL,
                       check=True, timeout=30)
        return True
    except Exception as e:
        log("session", "could not install %s: %s" % (path, e))
        return False


# Set when this boot (re)installed the CA: docker then restarts to take it.
_CA_INSTALLED_THIS_BOOT = threading.Event()


# Work a boot task leaves for after the shell pool is up (main runs these on
# a background thread).
_AFTER_SHELL = []


def _ca_already_trusted(pem):
    """True when `pem` is what an earlier boot installed: the same bytes in
    ca-certificates' source and node's copy, and its body in the system
    bundle that update-ca-certificates builds."""
    try:
        with open(pem, "rb") as f:
            want = f.read()
        for path in ("/usr/local/share/ca-certificates/bromure-ca.crt", "/etc/ssl/certs/bromure-ca.pem"):
            with open(path, "rb") as f:
                if f.read() != want:
                    return False
        body = b"".join(l.strip() for l in want.splitlines()
                        if l.strip() and not l.startswith(b"-----"))
        with open("/etc/ssl/certs/ca-certificates.crt", "rb") as f:
            bundle = b"".join(l.strip() for l in f.read().splitlines())
        return bool(body) and body in bundle
    except OSError:
        return False


def task_install_ca():
    """Install the host's MITM CA into the system trust store so every TLS
    client in the VM trusts the forged per-host leaves the proxy presents."""
    pem = os.path.join(META, "bromure-ca.pem")
    if not os.access(pem, os.R_OK):
        return
    if _ca_already_trusted(pem):
        # The same CA from an earlier boot (the system disk persists):
        # update-ca-certificates, a quarter second of every boot, has
        # nothing to do.
        log("session", "MITM CA already in the trust store")
    else:
        _sudo(["install", "-m", "0644", pem,
               "/usr/local/share/ca-certificates/bromure-ca.crt"])
        _sudo(["update-ca-certificates"])
        _CA_INSTALLED_THIS_BOOT.set()
        # node respects NODE_EXTRA_CA_CERTS pointing at the raw PEM.
        _sudo(["install", "-m", "0644", pem, "/etc/ssl/certs/bromure-ca.pem"])

    # Deliver the CA-trust env beyond the interactive shell: /etc/profile.d for
    # login shells, /etc/environment (PAM) for ssh-cmd and cron. systemd system
    # services read neither — dockerd gets its own drop-in; other units are rare
    # in an agent VM.
    profile_d = "# Generated by Bromure AC.\n" + "".join(
        f'export {k}="{v}"\n' for k, v in _CA_TRUST_ENV.items())
    _sudo_write("/etc/profile.d/bromure-ca.sh", profile_d)
    _merge_etc_environment(_CA_TRUST_ENV)

    # Java trust — install the sync script + apt hook so a JRE added LATER still
    # trusts the CA, then run it once for a JVM that's already here (base image
    # or resumed session).
    _sudo_write(_JAVA_CA_SYNC_PATH, _JAVA_CA_SYNC, mode="0755")
    _sudo_write(_JAVA_CA_APT_HOOK_PATH, _JAVA_CA_APT_HOOK)
    def java_sync():
        if _sudo([_JAVA_CA_SYNC_PATH]).returncode == 0 and shutil.which("keytool"):
            log("session", "synced MITM CA into Java trust store")
    if _CA_INSTALLED_THIS_BOOT.is_set():
        java_sync()
    else:
        # The same CA as the last boot: a JVM that appeared since without
        # apt (whose hook runs the sync) gets it shortly, off the boot's path.
        _AFTER_SHELL.append(java_sync)

    # Containers: the runc wrapper and its helper (see _RUNC_WRAPPER). The
    # helper first, so the wrapper never finds a half-installed one.
    if (_install_file_atomic(_RUNC_CA_HELPER_PATH, _RUNC_CA_HELPER)
            and _install_file_atomic(_RUNC_WRAPPER_PATH, _RUNC_WRAPPER)):
        log("session", "installed the MITM CA for containers (runc wrapper)")

    log("session", "installed MITM CA")


DOCKER_REGISTRIES_FILE = os.path.join(META, "docker-registries.txt")
DOCKER_DAEMON_JSON = "/etc/docker/daemon.json"


def _meta_no_proxy():
    """NO_PROXY as the host wrote it into proxy.env (VM subnet, cluster
    nodes, registries) — dockerd must skip the proxy for those too, or a
    `docker push` to a registry on the VM LAN would be sent to the host
    proxy, which can't reach the guests."""
    try:
        with open(os.path.join(META, "proxy.env")) as f:
            for line in f:
                line = line.strip()
                if line.startswith("export NO_PROXY="):
                    return line.split("=", 1)[1].strip().strip("'\"")
    except OSError:
        pass
    return "localhost,127.0.0.1,::1"


def _docker_registries():
    """Insecure (plain-HTTP) registries the host lists for this workspace."""
    try:
        with open(DOCKER_REGISTRIES_FILE) as f:
            return [l.strip() for l in f if l.strip() and not l.startswith("#")]
    except OSError:
        return []


def _docker_daemon_json_text(registries):
    current = {}
    try:
        with open(DOCKER_DAEMON_JSON) as f:
            current = json.load(f) or {}
    except (OSError, ValueError):
        current = {}
    if registries:
        current["insecure-registries"] = sorted(set(registries))
    else:
        current.pop("insecure-registries", None)
    return json.dumps(current, indent=2, sort_keys=True) + "\n"


def _docker_proxy_fragment():
    return (DOCKER_PROXY_FRAGMENT.replace(
        'Environment="NO_PROXY=localhost,127.0.0.1,::1"',
        'Environment="NO_PROXY=%s"' % _meta_no_proxy()))


def _apply_docker_config(restart_if_unchanged):
    """Write the proxy drop-in + daemon.json; restart dockerd when anything
    changed (or unconditionally on the boot pass). Returns True when it
    restarted."""
    def differs(path, text):
        try:
            with open(path) as f:
                return f.read() != text
        except OSError:
            return True
    frag = _docker_proxy_fragment()
    frag_path = "/etc/systemd/system/docker.service.d/bromure-proxy.conf"
    daemon = _docker_daemon_json_text(_docker_registries())
    frag_changed, daemon_changed = differs(frag_path, frag), differs(DOCKER_DAEMON_JSON, daemon)
    # Unchanged since the last boot (the system disk persists): nothing to
    # write, reload or restart -- daemon-reload alone is ~80 ms of a boot.
    if not (frag_changed or daemon_changed or restart_if_unchanged):
        return False
    if frag_changed:
        _sudo(["mkdir", "-p", "/etc/systemd/system/docker.service.d"])
        try:
            subprocess.run(["sudo", "tee", frag_path], input=frag, text=True,
                           stdout=_DEVNULL, stderr=_DEVNULL)
        except Exception:
            return False
    if daemon_changed:
        _sudo(["mkdir", "-p", "/etc/docker"])
        try:
            subprocess.run(["sudo", "tee", DOCKER_DAEMON_JSON], input=daemon, text=True,
                           stdout=_DEVNULL, stderr=_DEVNULL)
        except Exception:
            return False
    _sudo(["systemctl", "daemon-reload"])
    # Queued, not waited for: docker.service is ordered after
    # network-online.target, so a synchronous restart at boot sat out
    # systemd-networkd-wait-online (~1-2 s) before the shell could start.
    # Early in boot, before docker has started, the queued restart is just
    # its one start, with this config.
    # try-restart: a dockerd that isn't running (it starts on demand) reads
    # this configuration when it does start.
    if _sudo(["systemctl", "try-restart", "--no-block", "docker"]).returncode == 0:
        log("session", "docker configured (proxy + CA + %d insecure registr%s)"
            % (len(_docker_registries()), "y" if len(_docker_registries()) == 1 else "ies"))
        return True
    log("session", "docker restart failed (non-fatal)")
    return False


_APT_FORCE_IPV4_PATH = "/etc/apt/apt.conf.d/99force-ipv4"
_APT_FORCE_IPV4 = 'Acquire::ForceIPv4 "true";\n'


def task_apt_force_ipv4():
    """apt over IPv4 only. Newer images bake this in; an older one gets it
    here, since a LAN can hand the VM a v6 address and route with no v6
    egress behind them, and apt then waits on every mirror's AAAA record."""
    try:
        with open(_APT_FORCE_IPV4_PATH, encoding="utf-8") as f:
            if f.read() == _APT_FORCE_IPV4:
                return
    except OSError:
        pass
    _sudo_write(_APT_FORCE_IPV4_PATH, _APT_FORCE_IPV4)
    log("session", "apt pinned to IPv4")


_DOCKER_BOOT_WANTS = ("/etc/systemd/system/multi-user.target.wants/docker.service",
                      "/etc/systemd/system/multi-user.target.wants/containerd.service")


def task_docker_on_demand():
    """dockerd and containerd start when docker is first used (docker.socket),
    not at every boot: ~100 MB and a burst of boot-time CPU a workspace that
    never runs a container doesn't pay. Converges a system disk made before
    the image did this itself; this boot's dockerd, if it started, stays."""
    if not shutil.which("docker"):
        return
    if not any(os.path.lexists(p) for p in _DOCKER_BOOT_WANTS):
        return
    if _sudo(["sh", "-c", "systemctl disable docker.service containerd.service >/dev/null 2>&1; "
                          "systemctl enable docker.socket >/dev/null 2>&1"]).returncode == 0:
        log("session", "docker now starts on demand (docker.socket)")


# As root: prints the first saved container with a restart policy, if any.
_DOCKER_RESTART_POLICY_SCRIPT = (
    "grep -lsE '\"RestartPolicy\":\\{\"Name\":\"(always|unless-stopped|on-failure)\"' "
    "/var/lib/docker/containers/*/hostconfig.json 2>/dev/null | head -1")


def task_docker_autostart():
    """Containers meant to come back by themselves (a restart policy) only do
    once dockerd runs: start it, after the boot's critical path, when there
    is one. Nothing to do otherwise. Under the strict sandbox there's no sudo
    left by now: its root script schedules the same start instead
    (task_strict_sandbox)."""
    if not shutil.which("docker") or _docker_running() or not _have_sudo():
        return
    script = _DOCKER_RESTART_POLICY_SCRIPT
    try:
        p = subprocess.run(["sudo", "sh", "-c", script], capture_output=True, text=True,
                           timeout=30, env=_sys_env())
    except (OSError, subprocess.TimeoutExpired):
        return
    if p.stdout.strip():
        _sudo(["systemctl", "start", "--no-block", "docker"])
        log("session", "docker started: a container has a restart policy")


def task_apt_and_docker_proxy():
    """Drop stale bake-time apt proxy config; wire dockerd through the bridge
    (proxy env + freshly installed CA + the bromure registries) and restart it."""
    stale = "/etc/apt/apt.conf.d/99-bromure-proxy"
    if os.path.isfile(stale):
        _sudo(["rm", "-f", stale])
        log("session", "removed stale bake-time apt proxy config")
    if not shutil.which("docker"):
        return
    # A restart even with the files unchanged only when this boot installed a
    # new CA (dockerd reads the system bundle as it starts).
    _apply_docker_config(restart_if_unchanged=_CA_INSTALLED_THIS_BOOT.is_set())


def docker_registries_watcher_service():
    """A registry appeared or went away while the workspace runs: the host
    rewrites docker-registries.txt (and proxy.env's NO_PROXY); re-apply and
    bounce dockerd only when the effective config changed."""
    if not shutil.which("docker"):
        while True:
            time.sleep(3600)
    last = None
    while True:
        time.sleep(5)
        try:
            sig = (os.stat(DOCKER_REGISTRIES_FILE).st_mtime if os.path.exists(DOCKER_REGISTRIES_FILE) else 0,
                   os.stat(os.path.join(META, "proxy.env")).st_mtime if os.path.exists(os.path.join(META, "proxy.env")) else 0)
        except OSError:
            continue
        if last is None:
            last = sig
            continue
        if sig != last:
            last = sig
            _apply_docker_config(restart_if_unchanged=False)


def task_set_timezone():
    """Match macOS's timezone at session start (host writes /mnt/bromure-meta/tz)."""
    tzfile = os.path.join(META, "tz")
    if not os.access(tzfile, os.R_OK):
        return
    try:
        with open(tzfile) as f:
            tzid = f.readline().strip()
    except OSError:
        return
    if not tzid:
        return
    if not os.path.exists("/usr/share/zoneinfo/" + tzid):
        return
    try:
        current = os.path.realpath("/etc/localtime")
    except OSError:
        current = ""
    if current == os.path.realpath("/usr/share/zoneinfo/" + tzid):
        os.environ["TZ"] = tzid      # already so: no timedatectl round trip
        return
    if _sudo(["timedatectl", "set-timezone", tzid]).returncode != 0:
        _sudo(["ln", "-sf", "/usr/share/zoneinfo/" + tzid, "/etc/localtime"])
    os.environ["TZ"] = tzid
    log("session", "timezone set to " + tzid)


def task_folder_shares():
    """Materialize per-profile folder shares as ~/<basename> symlinks. Each
    /mnt/bromure-meta/shares.txt entry is "<slot-index> <basename>"; the slot is
    mounted at /mnt/bromure-share-<N>. Sweep stale share symlinks first."""
    home = os.path.expanduser("~")
    # Sweep any top-level symlink pointing at a share slot (precise: only
    # /mnt/bromure-share-* targets, like the shell's `find -lname`).
    try:
        for entry in os.listdir(home):
            full = os.path.join(home, entry)
            if os.path.islink(full):
                try:
                    tgt = os.readlink(full)
                except OSError:
                    continue
                if tgt.startswith("/mnt/bromure-share-"):
                    try:
                        os.unlink(full)
                    except OSError:
                        pass
    except OSError:
        pass
    sharesfile = os.path.join(META, "shares.txt")
    if not os.access(sharesfile, os.R_OK):
        return
    try:
        with open(sharesfile) as f:
            lines = f.read().splitlines()
    except OSError:
        return
    for line in lines:
        parts = line.split(" ", 1)
        if len(parts) < 2:
            continue
        idx, name = parts[0], parts[1]
        if not idx or not name:
            continue
        src = "/mnt/bromure-share-" + idx
        dst = os.path.join(home, name)
        if os.path.isdir(src) and not os.path.exists(dst):
            try:
                os.symlink(src, dst)
                log("session", "symlinked ~/%s → %s" % (name, src))
            except OSError:
                log("session", "FAILED ln -s for ~/%s" % name)
        if os.path.isdir(src) and (shutil.which("grok")
                                   or os.path.isdir(os.path.join(home, ".grok"))):
            # The share is a folder the user handed this workspace: no
            # "Do you trust the contents of this directory?" from Grok when
            # it's started there by hand (the symlink resolves to src).
            _pretrust("grok", src)


def task_reapply_binfmt():
    """Re-apply cross-arch emulation if enabled in a prior session. binfmt_misc
    registrations are wiped on reboot; the tonistiigi/binfmt image is cached, so
    re-running is fast + offline. Runs after dockerd is up so it never delays
    the session (one-shot background thread, not supervised)."""
    marker = os.path.join(os.path.expanduser("~"), ".bromure-binfmt-enabled")
    if not os.path.isfile(marker) or not shutil.which("docker"):
        return
    for _ in range(30):
        if subprocess.run(["docker", "info"], stdout=_DEVNULL,
                          stderr=_DEVNULL).returncode == 0:
            break
        time.sleep(1)
    if subprocess.run(
            ["docker", "run", "--privileged", "--rm", "tonistiigi/binfmt",
             "--install", "all"], stdout=_DEVNULL,
            stderr=_DEVNULL).returncode == 0:
        log("session", "re-applied binfmt emulation")


def resume_watcher_service():
    """Clock resync: VZ freezes CLOCK_REALTIME during saveMachineState and
    while the Mac sleeps, and the image runs no time daemon, so the wall clock
    stays behind. The host writes the current Unix ts into
    /mnt/bromure-meta/.resume-signal right after vm.resume() and when the Mac
    wakes; we set the clock when the signal is AHEAD of our
    own clock. Polling (not inotify): virtiofs doesn't reliably deliver inotify
    for host-side writes. Absorbs both the old root systemd watcher and the
    spice respawner (spice is gone).

    Forward-only, not skip-stale-at-start: the meta share is restaged (with
    the new daemon source) BEFORE the VM resumes, so a hot upgrade can exit
    the old daemon between the host writing the signal and this loop's next
    poll — the old behaviour (treat whatever value exists at daemon start as
    already handled) then swallowed the pending resync and left the clock at
    suspend time until timesyncd noticed (TLS through the proxy fails with
    "certificate not yet valid" meanwhile). A resume signal is only ever
    meaningful when it's ahead of the guest clock — the clock only LAGS after
    a resume — so "apply iff ts > now" is race-free across respawns and
    ignores genuinely stale values without needing persisted state."""
    signal_path = os.path.join(META, ".resume-signal")
    last = ""
    while _RUNNING.is_set():
        ts = ""
        try:
            with open(signal_path) as f:
                ts = f.read().strip()
        except OSError:
            ts = ""
        if ts and ts != last:
            last = ts
            if not _have_sudo():
                pass    # strict: attestd (root) applies it
            elif ts.isdigit() and int(ts) > time.time():
                if _sudo(["date", "-u", "-s", "@" + ts]).returncode == 0:
                    log("resume", "clock set (target ts=%s)" % ts)
                else:
                    log("resume", "could not set the clock (target ts=%s)" % ts)
            else:
                log("resume", "ignoring stale/non-forward signal: %r" % ts)
        time.sleep(2)


def ip_reporter_service():
    """Every 5s write the primary IPv4 to the outbox (host surfaces it)."""
    ippath = os.path.join(OUTBOX, "ip.txt")
    while _RUNNING.is_set():
        out = _sys_capture(["hostname", "-I"], "the VM's address")
        ip = out.split()[0] if out.split() else ""
        if ip:
            try:
                with open(ippath, "w") as f:
                    f.write(ip + "\n")
            except OSError:
                pass
        time.sleep(5)


# ─────────────────────────────── §10 main() ────────────────────────────────
def _on_signal(signum, frame):
    """Stop the world. Registered ONLY on the main thread (signal.signal is
    main-thread-only) — never inside an absorbed service."""
    _RUNNING.clear()


# ---------------------------------------------------------------------------
# Strict sandbox (OpenShell binary identity): the host marks the workspace by
# staging `strict-sandbox` in the meta share. Before any agent code runs,
# agentd starts the root attestor (bromure-attestd, a supervised root unit the
# agent user can't touch), then revokes that user's root paths — sudo, the
# docker group, the autologin console — and exits so systemd restarts it with
# the reduced credentials. Everything agentd spawns afterwards (tmux, the
# agents) inherits no way back to root, which is what makes the attestor's
# answers trustworthy to the host.
# ---------------------------------------------------------------------------
STRICT_MARKER = os.path.join(META, "strict-sandbox")
STRICT_DONE = os.environ.get("BROMURE_STRICT_DONE", "/run/bromure-strict.done")


def strict_sandbox_requested():
    return os.path.exists(STRICT_MARKER)


def strict_sandbox_applied():
    return os.path.exists(STRICT_DONE)


_STRICT_UNAPPLIED = False    # requested, but we could not apply it


_SUDO_STATE = {"known": False, "value": False}


def _have_sudo(probe=False):
    """Can this process still use sudo? Cached, and false forever under strict.

    Every FAILED `sudo` is still a real privilege gain before its policy refuses:
    the binary is setuid root, so the exec raises euid to 0 and only then does
    sudo decide. `ports_loop_service` ran `sudo -n ss -tulnpH` every three
    seconds, which on a strict workspace meant a `cred_gain` event roughly every
    70 seconds from agentd itself — about twenty in five idle minutes, enough to
    trip the host's watchdog on a workspace where nothing was happening.
    
    So once the strict sandbox has been applied the answer is no, without
    execing anything to find out.
    """
    if strict_sandbox_applied():
        return False
    if _SUDO_STATE["known"] and not probe:
        return _SUDO_STATE["value"]
    try:
        value = subprocess.run(["sudo", "-n", "true"], capture_output=True,
                               timeout=30).returncode == 0
    except (OSError, subprocess.SubprocessError):
        value = False
    _SUDO_STATE.update(known=True, value=value)
    return value


# Set when the root script finished without the attestor becoming ready. The
# host cannot be told through `sandbox_status` -- attestd is what sends that --
# so this is what the shell channel reports instead.
_ATTESTOR_FAILED = []


def guest_warnings():
    """Things the host should know that `sandbox_status` cannot carry.

    Deliberately short: this rides on every exec reply, so anything that is not
    worth repeating does not belong here.
    """
    notes = []
    if _ATTESTOR_FAILED:
        notes.append("the attestor did not start; binary-scoped network rules "
                     "fail closed for this boot (see the agentd journal for "
                     "ATTESTD-DIAG)")
    if _STRICT_UNAPPLIED:
        notes.append("the strict sandbox was requested and could not be applied")
    return notes


def task_strict_sandbox():
    global _STRICT_UNAPPLIED
    if not strict_sandbox_requested() or strict_sandbox_applied():
        return
    if not _have_sudo():
        # Strict was asked for, its marker is absent, and there is no sudo to
        # apply it with. Exiting 75 here is what turned one bad state into a
        # permanent restart loop with no shell connection and no way in. Say so,
        # keep running so the host can reach us, and refuse to start a session.
        _STRICT_UNAPPLIED = True
        log("strict", "cannot apply: no sudo and no strict marker. The "
                      "workspace will start no session; the host can still "
                      "reach agentd.")
        return
    attestd = os.path.join(META, "bromure-attestd.py")
    sentryd = os.path.join(META, "bromure-sentryd")
    sandboxd = os.path.join(META, "bromure-sandboxd")
    strictd = os.path.join(META, "bromure-strict.py")
    # EVERY root helper starts here, BEFORE the revocation, because after it
    # there is no sudo left to start anything with. That is not a nicety: the
    # first version of this work started bromure-sandboxd from a task that runs
    # on the post-revocation restart, so every strict workspace with an
    # OpenShell policy got no session at all.
    script = r"""
systemctl stop getty@tty1.service >/dev/null 2>&1
systemctl mask --runtime getty@tty1.service >/dev/null 2>&1
loginctl terminate-user ubuntu >/dev/null 2>&1
rm -f /run/bromure-attestd.ready
if [ -r %(attestd)s ]; then
  # reset-failed FIRST, and StartLimitIntervalSec=0, for exactly the reason
  # spelled out at bromure-sandboxd below: `Restart=always` with systemd's
  # default start limit means five exits in ten seconds leave the unit FAILED
  # and its name blocked, so a transient early-boot problem becomes a workspace
  # that never talks to the host for the rest of the boot. sandboxd got this
  # treatment rounds ago; attestd did not, and it is the more important of the
  # two -- without the attestor the host fails closed on every binary rule.
  systemctl reset-failed bromure-attestd >/dev/null 2>&1
  systemd-run --unit=bromure-attestd --collect -p Restart=always -p RestartSec=1 -p StartLimitIntervalSec=0 %(setenv)s /usr/bin/python3 %(attestd)s >/dev/null 2>&1
  for i in $(seq 1 100); do [ -f /run/bromure-attestd.ready ] && break; sleep 0.1; done
  # If it did not come up, say WHY while we are still root -- after the
  # revocation below there is no sudo left to ask systemd anything with, and
  # "attestor NOT connected" on its own tells nobody what to do. This goes to
  # stdout, which agentd captures and logs.
  if [ ! -f /run/bromure-attestd.ready ]; then
    echo "ATTESTD-DIAG unit=$(systemctl is-active bromure-attestd 2>&1) result=$(systemctl show -p Result --value bromure-attestd 2>&1) nrestarts=$(systemctl show -p NRestarts --value bromure-attestd 2>&1)"
    journalctl -u bromure-attestd --no-pager -n 20 2>&1 | sed 's/^/ATTESTD-LOG /'
  fi
fi
# The kernel sentry, then the sandbox supervisor. Both are root-only and both
# must be started before the revocation; the sentry additionally has to load
# before it raises lockdown, after which no unsigned module loads at all.
#
# The sentry loader runs in ITS OWN UNIT, not inline. For a kernel the host has
# no module staged for yet it waits for one and may then build one here -- far
# longer than this script's 60 s. Inline, the timeout killed the script before
# the supervisor started and before the revocation below: a workspace with no
# sandbox, no session and sudo intact. A `hard` sentry holds the SESSION
# instead (create_session waits for the loader to finish).
if [ -r %(spec)s ] && [ -r %(sentryd)s ]; then
  systemctl reset-failed %(sentryunit)s >/dev/null 2>&1
  systemd-run --unit=%(sentryunit)s --collect -p Restart=no %(setenv)s /usr/bin/python3 %(sentryd)s >/dev/null 2>&1
fi
if [ -r %(spec)s ] && [ -r %(sandboxd)s ]; then
  # Clear any leftover failed unit first: a unit that hit systemd's start limit
  # stays in the failed state and BLOCKS a fresh start with the same name, which
  # turns one transient problem into a permanently sessionless workspace.
  systemctl reset-failed bromure-sandboxd >/dev/null 2>&1
  systemd-run --unit=bromure-sandboxd --collect -p TimeoutStopSec=5 -p Restart=on-failure -p RestartSec=1 -p StartLimitIntervalSec=0 %(setenv)s /usr/bin/python3 %(sandboxd)s >/dev/null 2>&1
  for i in $(seq 1 200); do [ -S %(ctl)s ] && break; sleep 0.1; done
fi
# A unit whose only job is to tell the sentry that shutdown has begun, while
# systemd is still stopping things. The reboot notifier in the module fires long
# after userspace has finished unmounting, so without this the last rows in every
# workspace's timeline are `mount: /` and `mount: /home/ubuntu` from pid 1's
# umount helpers, judged as session activity.
#
# Conflicts=shutdown.target + Before=shutdown.target puts its ExecStop at the
# front of the stop transaction. RemainAfterExit keeps it "active" so there is a
# stop to run.
if [ -r %(spec)s ]; then
  cat > /run/systemd/system/bromure-shutdown-phase.service <<'UNIT'
[Unit]
Description=Tell the Bromure sentry that shutdown has begun
DefaultDependencies=no
Conflicts=shutdown.target
Before=shutdown.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/true
ExecStop=/bin/sh -c 'echo 2 > /sys/module/bromure_sentry/parameters/phase 2>/dev/null || true'
UNIT
  systemctl daemon-reload >/dev/null 2>&1
  systemctl start bromure-shutdown-phase.service >/dev/null 2>&1
fi
# Containers meant to come back by themselves (a restart policy) need dockerd,
# which starts on demand now (task_docker_on_demand). After the revocation below
# nothing in agentd can start it -- task_docker_autostart, which does it on
# other workspaces after the shell, has no sudo left -- so it's scheduled here,
# as root, a few seconds on: past the boot's critical path, like the other.
if command -v docker >/dev/null 2>&1 && ! systemctl is-active --quiet docker.service \
   && [ -n "$(%(docker_restart)s)" ]; then
  systemctl reset-failed bromure-docker-autostart.timer bromure-docker-autostart.service >/dev/null 2>&1
  systemd-run --unit=bromure-docker-autostart --collect --on-active=5 /bin/systemctl start --no-block docker.service >/dev/null 2>&1
fi
# Revoke regardless: without the attestor the host fails closed on binaries.
#
# RUNTIME ONLY. This used to edit the disk -- rm the NOPASSWD drop-in, write a
# denial, gpasswd the user out of docker/sudo/lxd/adm -- on a root filesystem
# that PERSISTS across reboots, while its completion marker lived in /run, which
# does not. So the second boot of a strict workspace found sudo already gone,
# could not run this script at all, exited 75, and restart-looped forever with
# the host seeing neither 5800 nor 5840. And turning strict off never gave the
# user back sudo or docker, because nothing undid the edits.
#
# bromure-strict.py bind-mounts replacements from /run instead. The kernel drops
# them at reboot, so every boot starts from the stock image state.
/usr/bin/python3 %(strictd)s apply >/dev/null 2>&1
touch %(done)s
[ -f /run/bromure-attestd.ready ]
""" % {"attestd": shlex.quote(attestd), "sentryd": shlex.quote(sentryd),
       "sandboxd": shlex.quote(sandboxd), "spec": shlex.quote(OPENSHELL_SPEC),
       "sentryunit": SENTRY_UNIT,
       "ctl": shlex.quote(SANDBOX_CTL), "setenv": _systemd_setenv(),
       "strictd": shlex.quote(strictd), "done": STRICT_DONE,
       "docker_restart": _DOCKER_RESTART_POLICY_SCRIPT}
    p = subprocess.run(["sudo", "-n", "sh", "-c", script], capture_output=True, text=True, timeout=60)
    # The script just took sudo away. Anything in this incarnation that asks
    # again must get the new answer, not the one cached before the revocation --
    # otherwise agentd execs a sudo that can only fail, which is a real
    # credential gain (see _have_sudo).
    _SUDO_STATE.update(known=False, value=False)
    if p.returncode == 0:
        log("strict", "applied (attestor connected); restarting with reduced "
                      "credentials")
    else:
        # The attestor is the ONLY channel for sandbox_status, so a workspace
        # without one cannot report its own problem through the usual route --
        # which is why the diagnosis is dragged out of the root script here and
        # logged with a greppable prefix. Without the attestor the host fails
        # closed on every binary-scoped network rule: `curl` simply does not
        # work, all boot, and nothing else says why.
        _ATTESTOR_FAILED.append(True)
        log("strict", "ATTESTOR DID NOT START — binary network rules will fail "
                      "closed for this whole boot")
        for line in (p.stdout or "").splitlines():
            if line.startswith("ATTESTD-"):
                log("strict", line)
        if not (p.stdout or "").strip():
            log("strict", "and the root script captured no diagnosis "
                          "(rc=%d, stderr=%s)" % (p.returncode,
                                                  (p.stderr or "").strip()[:200]))
    # systemd (Restart=always) brings agentd back without the groups it had.
    os._exit(75)


def task_openshell_root_helpers():
    """Start every root helper, for a workspace WITHOUT the strict sandbox.

    With strict, the root script in `task_strict_sandbox` does all of this
    before revoking sudo — this task would have no sudo left to do it with. The
    ORDER is the same in both places, and it matters:

    1. **attestd**, first, because it owns the one connection the host accepts
       on 5840 and is the ONLY channel for `sandbox_status`. It used to be
       started only by `task_strict_sandbox`, so a workspace that merely
       switched the kernel sentry on ran with no attestor at all: the host saw
       no status, never ran its cross-check, and had no "Guest sandbox" row.
       Its binary-identity answers are not trustworthy without strict — the
       agent still has sudo — but the host only enforces binaries under strict,
       and status is what it needs here.
    2. **bromure-sentryd**, which must load the module before it raises
       lockdown, after which no unsigned module loads at all.
    3. **bromure-sandboxd**, which owns the tmux server.
    """
    if not openshell_requested() or strict_sandbox_requested():
        return

    attestd = os.path.join(META, "bromure-attestd.py")
    if os.access(attestd, os.R_OK):
        p = subprocess.run(
            ["sudo", "-n", "systemd-run", "--unit=bromure-attestd", "--collect",
             "-p", "Restart=always", "-p", "RestartSec=1",
             "/usr/bin/python3", attestd],
            capture_output=True, text=True, timeout=120)
        log("attestd", "start exit=%d %s"
            % (p.returncode, p.stderr.strip()[-160:]))
    else:
        log("attestd", "not staged; the host will receive no sandbox_status")

    loader = os.path.join(META, "bromure-sentryd")
    if os.access(loader, os.R_OK):
        # Its own unit, as in the strict root script: the loader's wait and
        # local build can outlast any timeout here, and a timeout would skip
        # starting the supervisor below. A `hard` sentry holds the session.
        subprocess.run(["sudo", "-n", "systemctl", "reset-failed", SENTRY_UNIT],
                       capture_output=True, timeout=30)
        p = subprocess.run(
            ["sudo", "-n", "systemd-run", "--unit=" + SENTRY_UNIT, "--collect",
             "-p", "Restart=no", *_systemd_setenv_args(), "/usr/bin/python3", loader],
            capture_output=True, text=True, timeout=120)
        log("sentry", "loader started exit=%d %s"
            % (p.returncode, p.stderr.strip()[-200:]))

    launcher = os.path.join(META, "bromure-sandboxd")
    if os.access(launcher, os.R_OK) and not os.path.exists(SANDBOX_CTL):
        # See the note in task_strict_sandbox: a failed unit blocks its own name.
        subprocess.run(["sudo", "-n", "systemctl", "reset-failed",
                        "bromure-sandboxd"], capture_output=True, timeout=30)
        p = subprocess.run(
            ["sudo", "-n", "systemd-run", "--unit=bromure-sandboxd", "--collect",
             "-p", "TimeoutStopSec=5",
             "-p", "Restart=on-failure", "-p", "RestartSec=1",
             "-p", "StartLimitIntervalSec=0",
             *_systemd_setenv_args(), "/usr/bin/python3", launcher],
            capture_output=True, text=True, timeout=120)
        if p.returncode != 0:
            log("sandbox", "could not start the supervisor: %s"
                % p.stderr.strip()[-200:])


def task_openshell_sandbox():
    """Make sure the sandbox supervisor is running, then adopt its status.

    The supervisor is started elsewhere — by `task_strict_sandbox`'s root script
    under strict, by `task_openshell_root_helpers` without it — in both cases
    while sudo still exists. This function never needs sudo, which is why it can
    run on every later agentd incarnation (upgrade, crash, the post-revocation
    restart) and still work.
    """
    if not openshell_requested():
        return
    launcher = os.path.join(META, "bromure-sandboxd")
    if not os.access(launcher, os.R_OK):
        return

    deadline = time.time() + 30.0
    while time.time() < deadline:
        if os.path.exists(SANDBOX_CTL):
            break
        time.sleep(0.2)

    _load_sandbox_status()
    if _STRICT_UNAPPLIED:
        log("sandbox", "NOTE: the strict sandbox could not be applied; the "
                       "status below describes a workspace with no session")
    log("sandbox", "filesystem=%s seccomp=%s sentry_socket=%s server_pid=%s"
        % (_SANDBOX.get("filesystem"), _SANDBOX.get("seccomp"),
           _SANDBOX.get("tmux_socket"), _SANDBOX.get("server_pid")))
    for warning in (_SANDBOX.get("warnings") or []):
        log("sandbox", "warning: %s" % warning)
    if not _SANDBOX:
        log("sandbox", "supervisor published no status; no session will start")


def _run_once(name, fn):
    """Run a one-shot startup task; log and swallow any failure (non-fatal).
    A task that took a while says so: the boot's time is counted in these."""
    t0 = time.monotonic()
    try:
        fn()
    except Exception:
        log("session", "one-shot '%s' failed:\n%s"
            % (name, traceback.format_exc()))
    ms = (time.monotonic() - t0) * 1000
    if ms >= _TASK_LOG_MS:
        log("boot", "task %s: %.0f ms" % (name, ms))


# One-shot tasks slower than this are logged (BROMURE_BOOT_TRACE in the
# meta share's environment: every one).
_TASK_LOG_MS = 25.0


def main():
    # 0. Before any thread allocates (see fix_mmap_threshold).
    mmap_fixed = fix_mmap_threshold()
    # 1. Parse env / basic setup.
    signal.signal(signal.SIGTERM, _on_signal)
    signal.signal(signal.SIGINT, _on_signal)
    compute_self_hash()
    log("agentd", "starting (pid %d, python %s, self %s, mmap threshold %s)"
        % (os.getpid(), sys.version.split()[0],
           (SELF_HASH[:8] if SELF_HASH else "?"),
           ("fixed" if mmap_fixed else "glibc's")))

    # Truncate the vm-bridge log on each run (the original bridge did this).
    try:
        open(BRIDGE_LOG_PATH, "w").close()
    except OSError:
        pass

    # 1b. Started early by the unit: nothing below runs before the boot has
    # mounted the local file systems and emptied /tmp.
    _wait_boot_gate()

    # 2. One-shot session tasks (each isolated; a failure never aborts boot).
    # Under an applied strict sandbox these privileged tasks already ran in
    # the first incarnation (and sudo is gone now): skip straight on.
    _DEFER_NUDGES.set()
    if not strict_sandbox_applied():
        _run_once("hostname", task_apply_hostname)
        # After the hostname (which rewrites /etc/hosts wholesale) and well
        # before the revocation (after which there is no sudo).
        _run_once("advisor-host", task_openshell_advisor_host)
        _run_once("unit", task_fix_systemd_unit)
        _run_once("mount-conditions", task_mount_conditions)
        _run_once("mtu", task_set_mtu)
        _run_once("ca", task_install_ca)
        _run_once("docker-on-demand", task_docker_on_demand)
        _run_once("docker-proxy", task_apt_and_docker_proxy)
        _run_once("apt-ipv4", task_apt_force_ipv4)
        _run_once("timezone", task_set_timezone)
        # Home storage BEFORE anything that touches ~ (folder-share symlinks,
        # the tmux session): on ext4/migrate boots this mounts the real home.
        _run_once("home", task_home_setup)
        _run_once("folder-shares", task_folder_shares)
        _run_once("agent-stubs", task_heal_agent_stubs)
        _run_once("bromure-open", task_bromure_open)
        # Only for workspaces without the strict sandbox; with strict, the root
        # script below starts attestd, the sentry and the supervisor before
        # revoking sudo, in that same order.
        _run_once("openshell-helpers", task_openshell_root_helpers)
        # Last privileged step, before anything agent-facing starts. Exits
        # the process when it applies (systemd restarts agentd). Under an
        # OpenShell policy its root script also starts bromure-sentryd and
        # bromure-sandboxd, because nothing can start them afterwards.
        _run_once("strict", task_strict_sandbox)
    # 2b. The host's control channel comes up BEFORE any session work.
    #
    # This ordering is a hard requirement, not a preference. Everything below is
    # one-shot setup that talks to a supervisor, a tmux server or a control
    # socket -- and anything that blocks there used to take the host's only way
    # of seeing into the VM with it. The symptom is indistinguishable from a dead
    # guest: "No shell connection", no journal (strict masks getty), and no exec
    # path to debug through. It happened, on a strict workspace, and cost a
    # round to find.
    #
    # With the shell service already up, a hung or slow session step is a
    # workspace with no panes that the host can still reach and diagnose.
    # The host bridges a command run in the guest relies on (the HTTP(S)
    # proxy, the SSH agent, AWS credentials, the local model engine, the
    # vsock and loopback relays, the token refreshers): up before the
    # shell, so a command the host can run finds them -- the session steps
    # after the shell can take seconds on a first boot (the Claude Code nudge
    # sweep). They need neither the sandbox status nor the session.
    bridges = [
        ("http-proxy", bridge_http_proxy_service),
        ("ssh-agent", bridge_ssh_agent_service),
        ("aws-creds", bridge_aws_creds_service),
        ("llm-engine", bridge_llm_engine_service),
        ("vsock-relay", vsock_relay_service),
        ("claude-token", claude_token_service),
        ("codex-token", codex_token_service),
        ("loopback-relay", loopback_relay_service),
    ]
    for name, fn in bridges:
        start_service(name, fn)
    # What the first command may rely on, then the boot's priority given
    # back before anything of the user's can be started.
    _run_once("first-command-gates", _wait_first_command_gates)
    _drop_boot_priority()
    start_service("shell", shell_agent_service)
    # Claude Code's nudge keys, which the home setup above left out so the
    # shell wouldn't wait for the sweep: before the session starts Claude.
    _run_once("claude-nudges", task_claude_nudges)

    # Runs on every incarnation, including the post-revocation restart: it needs
    # no sudo once the supervisor exists.
    _run_once("sandbox", task_openshell_sandbox)
    _run_once("session", create_session)
    _SESSION_STEP_DONE.set()

    # One-shot background jobs (fire-and-forget, not supervised).
    def _after_shell():
        for fn in list(_AFTER_SHELL):
            _run_once("after-shell", fn)
        _run_once("docker-autostart", task_docker_autostart)
    threading.Thread(target=_after_shell, daemon=True).start()
    threading.Thread(target=task_reapply_binfmt, daemon=True).start()
    threading.Thread(target=task_fstrim, daemon=True).start()
    # Stale duplicate delegation entries in old Kimi project files — once
    # the login has written the user-scope MCP list.
    def _sweep_later():
        time.sleep(60)
        try:
            _sweep_stale_project_mcp()
        except Exception as e:
            log("agentd", "stale mcp sweep failed:", e)
    threading.Thread(target=_sweep_later, daemon=True).start()

    # 3. Supervised services — each isolated so one crash never kills the process.
    services = [
        ("roster", roster_loop_service),
        ("vmstat", vmstat_loop_service),
        ("liveness", liveness_service),
        ("oom-order", oom_order_service),
        ("malloc-trim", malloc_trim_service),
        ("ports", ports_loop_service),
        ("docker", docker_loop_service),
        ("command", command_loop_service),
        ("resume", resume_watcher_service),
        ("ip", ip_reporter_service),
        ("session-monitor", session_monitor_service),
        ("seed", seed_watcher_service),
        ("docker-registries", docker_registries_watcher_service),
        ("upgrade", upgrade_watcher),
    ]
    for name, fn in services:
        start_service(name, fn)

    log("agentd", "%d services started; supervising" % (len(bridges) + len(services)))

    # 4. Supervise forever (daemon threads die with the process on exit).
    while _RUNNING.is_set():
        time.sleep(1)

    log("agentd", "shutting down")


def prepare_image():
    """The first boot's image-wide work, done once when the image is
    installed: postinstall.sh runs this as root in the image's chroot, after
    the catalog steps. A new workspace then boots with the agent's current
    unit, its launcher (with this agent's bytecode already cached, under the
    key the launcher computes: the host stages this very file) and /boot/efi
    nofail, and finds Claude Code's nudge keys swept. Each part on its own;
    a failure is logged and skipped: the agent does it all at boot anyway."""
    import pwd

    def put(path, text, mode=0o644):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = path + ".bromure-new"
        with open(tmp, "w") as f:
            f.write(text)
            f.flush()
            os.fsync(f.fileno())
        os.chmod(tmp, mode)
        os.replace(tmp, path)

    def step(name, fn):
        try:
            fn()
            print("[prepare-image] %s" % name, flush=True)
        except Exception as e:
            print("[prepare-image] %s skipped: %s" % (name, e), flush=True)

    try:
        user = pwd.getpwnam("ubuntu")
    except KeyError:
        user = None

    def cache_dir():
        os.makedirs(_AGENTD_CACHE_DIR, exist_ok=True)
        os.chmod(_AGENTD_CACHE_DIR, 0o755)
        if user:
            os.chown(_AGENTD_CACHE_DIR, user.pw_uid, user.pw_gid)

    def launcher():
        put(_LAUNCHER_PATH, _LAUNCHER_CONTENT)

    def unit():
        put(_MODULES_LOAD_PATH, _MODULES_LOAD_CONTENT)
        put(_EARLY_ROOT_PATH, _EARLY_ROOT_CONTENT, 0o755)
        put(_EARLY_UNIT_PATH, _EARLY_UNIT_CONTENT)
        put(_END_SESSIONS_PATH, _END_SESSIONS_CONTENT, 0o755)
        put(_SESSIONS_UNIT_PATH, _SESSIONS_UNIT_CONTENT)
        put(_GATE_UNIT_PATH, _GATE_UNIT_CONTENT)
        put(_META_MOUNT_UNIT_PATH, _META_MOUNT_UNIT_CONTENT)
        put(_UNIT_PATH, _UNIT_CONTENT)

    def fstab():
        with open("/etc/fstab") as f:
            want = _fstab_efi_lazy(f.read())
        if want is not None:
            put("/etc/fstab", want)

    def bytecode():
        import marshal
        with open(os.path.abspath(__file__), "rb") as f:
            src = f.read()
        # Exactly the launcher's key and compile: same source, this Python.
        key = (hashlib.sha256(src).hexdigest() + " " + sys.version).encode()
        code = compile(src, "/mnt/bromure-meta/bromure-agentd.py", "exec")
        path = os.path.join(_AGENTD_CACHE_DIR, "agentd.bin")
        tmp = path + ".bromure-new"
        with open(tmp, "wb") as f:
            f.write(key + b"\n")
            marshal.dump(code, f)
        if user:
            os.chown(tmp, user.pw_uid, user.pw_gid)
        os.replace(tmp, path)

    def nudges():
        bundle = _claude_bundle()
        if not bundle:
            return
        st = os.stat(bundle)
        names = _nudge_names_grep(bundle)
        if names is None:
            names = _nudge_names_re(bundle) or set()
        keys = {n: (True if n.startswith("hasSeen") else _NUDGE_COUNT) for n in names if not n.endswith("Terms")}
        put(_NUDGE_IMAGE_CACHE, json.dumps({"path": bundle, "size": st.st_size, "mtime": int(st.st_mtime),
                                            "keys": keys}, indent=2, sort_keys=True))

    def docker_on_demand():
        for path in _DOCKER_BOOT_WANTS:
            if os.path.lexists(path):
                os.unlink(path)
        want = "/etc/systemd/system/sockets.target.wants/docker.socket"
        if shutil.which("docker") and not os.path.lexists(want):
            for unit in ("/usr/lib/systemd/system/docker.socket", "/lib/systemd/system/docker.socket"):
                if os.path.exists(unit):
                    os.makedirs(os.path.dirname(want), exist_ok=True)
                    os.symlink(unit, want)
                    break

    def binfmt_mount():
        unit = _binfmt_mount_unit()
        if unit:
            os.makedirs(os.path.dirname(_BINFMT_MOUNT_WANT), exist_ok=True)
            os.symlink(unit, _BINFMT_MOUNT_WANT)

    def mount_conditions():
        # An image baked before setup.sh wrote these (a catalog download):
        # without them its first boot logs a failed mount per unattached
        # share slot, until task_mount_conditions installs them for the next.
        for tag, unit in _MOUNT_SLOTS:
            put("/etc/systemd/system/%s.d/%s" % (unit, _MOUNT_DROPIN_NAME), _mount_condition_dropin(tag))

    step("agent cache directory", cache_dir)
    step("docker on demand", docker_on_demand)
    step("agent launcher", launcher)
    step("agent units (early start, early root setup, boot gate, meta mount)", unit)
    step("/boot/efi mounted on first access", fstab)
    step("binfmt_misc mounted at boot", binfmt_mount)
    step("virtiofs mount conditions", mount_conditions)
    step("agent bytecode cached", bytecode)
    step("Claude Code nudge keys swept", nudges)


if __name__ == "__main__" and sys.argv[1:2] == ["--prepare-image"]:
    prepare_image()
    sys.exit(0)

if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(0)
    except Exception:
        log("agentd", "fatal:\n" + traceback.format_exc())
        raise
