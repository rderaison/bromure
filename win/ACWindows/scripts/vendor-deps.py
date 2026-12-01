"""Checks out what the Windows build vendors into Vendor/ (gitignored), at
pinned tags, and applies patches/<name>.patch:
- swift-nio-ssl: no Windows branch in NIOSSL's Swift layer upstream;
- swift-nio-ssh: its CSPRNG wrapper traps on Windows;
- swift-nio: a full socket's WSAEWOULDBLOCK is an error on Windows;
- zlib and brotli: Linux links the system's libz and libbrotlidec for the
  content-coding decoders (CACLinuxShims/decode.c); Windows has neither, so
  they're built from source as C targets (CZlib, CBrotliDec).
Idempotent: a checkout already at its tag with the same patch is left alone.
To change a patch: edit Vendor/<name>, then
  git -C Vendor/<name> diff > patches/<name>.patch
"""
import hashlib, os, shutil, subprocess

PKG = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
VENDOR = os.path.join(PKG, "Vendor")


def zlib_layout(dest):
    """SwiftPM wants public headers in a directory of their own."""
    inc = os.path.join(dest, "include")
    os.makedirs(inc, exist_ok=True)
    for h in ("zlib.h", "zconf.h"):
        shutil.copy2(os.path.join(dest, h), os.path.join(inc, h))


DEPS = [
    # (name, url, tag, post-checkout step)
    # swift-nio: its Windows send/writev throw on WSAEWOULDBLOCK (callers
    # test POSIX's EWOULDBLOCK), so a full socket closes the channel.
    ("swift-nio", "https://github.com/apple/swift-nio.git", "2.105.2", None),
    ("swift-nio-ssl", "https://github.com/apple/swift-nio-ssl.git", "2.37.8", None),
    # NIOSSH traps for want of a CSPRNG off Apple/Linux (Windows has one).
    ("swift-nio-ssh", "https://github.com/apple/swift-nio-ssh.git", "0.15.2", None),
    ("zlib", "https://github.com/madler/zlib.git", "v1.3.1", zlib_layout),
    ("brotli", "https://github.com/google/brotli.git", "v1.1.0", None),
]


def git(*a, cwd=None):
    return subprocess.run(["git", "-c", "core.symlinks=false", "-c", "core.autocrlf=false",
                           "-c", "advice.detachedHead=false", *a],
                          cwd=cwd, check=True, capture_output=True, text=True).stdout


for name, url, tag, post in DEPS:
    dest = os.path.join(VENDOR, name)
    patch = os.path.join(PKG, "patches", name + ".patch")
    digest = hashlib.sha256(open(patch, "rb").read()).hexdigest() if os.path.exists(patch) else "none"
    stamp = os.path.join(dest, ".bromure-vendor")
    want = f"{tag} {digest}\n"
    if os.path.exists(stamp) and open(stamp).read() == want:
        continue
    if not os.path.isdir(os.path.join(dest, ".git")):
        os.makedirs(VENDOR, exist_ok=True)
        git("clone", "-q", "--depth", "1", "--branch", tag, url, dest)
    else:
        git("fetch", "-q", "--depth", "1", "origin", "tag", tag, cwd=dest)
        git("checkout", "-q", "-f", tag, cwd=dest)
        git("clean", "-qfdx", cwd=dest)
    git("config", "core.autocrlf", "false", cwd=dest)
    if digest != "none":
        git("apply", "--whitespace=nowarn", patch, cwd=dest)
    if post:
        post(dest)
    open(stamp, "w").write(want)
    print(f"vendored {name} {tag}" + (" (patched)" if digest != "none" else ""))
