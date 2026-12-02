"""Fetches gvproxy for Windows: the userspace NAT (gvisor-tap-vsock, as Podman
uses) every Bromure VM on Windows gets its network through: browser
sessions, the image bake's installer VM. Hyper-V gives these VMs no network
of their own; PasstUplink starts gvproxy and feeds it their frames.

The release asset gvproxy-windows.exe, checked against the SHA-256 below
(the release's own sha256sums). Bromure finds it beside its program
(MachineConfig.bundledHelper), so the build puts it there and the installer
ships it.

  python -I win/ACWindows/scripts/fetch-gvproxy.py <destination directory>

<destination>/gvproxy.exe
"""
import hashlib, os, sys, urllib.request

VERSION = "0.9.1"
SHA256 = "67d39fd25bb883814c4d0e6d914d717e3795719a08818c516391f032a2d171dc"
URL = f"https://github.com/containers/gvisor-tap-vsock/releases/download/v{VERSION}/gvproxy-windows.exe"


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    dest = sys.argv[1]
    exe = os.path.join(dest, "gvproxy.exe")
    stamp = os.path.join(dest, "version")
    if os.path.isfile(exe) and os.path.isfile(stamp) and open(stamp).read().strip() == VERSION:
        return
    with urllib.request.urlopen(URL) as r:
        data = r.read()
    got = hashlib.sha256(data).hexdigest()
    if got != SHA256:
        sys.exit(f"fetch-gvproxy: SHA-256 mismatch ({got})")
    os.makedirs(dest, exist_ok=True)
    with open(exe + ".part", "wb") as f:
        f.write(data)
    os.replace(exe + ".part", exe)
    with open(stamp, "w") as f:
        f.write(VERSION + "\n")
    print(f"gvproxy {VERSION} in {dest}")


if __name__ == "__main__":
    main()
