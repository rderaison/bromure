"""Fetches the Windows SDK's headers and x64 import libraries (the desktop's,
the UCRT's) from Microsoft's NuGet packages of it (Microsoft.Windows.SDK.CPP
and .x64), pinned and checked, and lays them out as an installed SDK, in
<dest>/Windows Kits/10/{Include,Lib}/<version>. Nothing is installed, no
administrator rights or Windows Installer service are needed (a Jenkins
agent running as a service has none to reach). For a build machine with no
Visual Studio (scripts/setup-windows-agent.sh); scripts/env.sh finds it
through WINDOWS_KITS.
  python -I fetch-windows-sdk.py <dest>
"""
import hashlib, os, shutil, sys, urllib.request, zipfile

VERSION = "10.0.22621.3233"  # the packages'; the SDK's folders are 10.0.22621.0
SDK = "10.0.22621.0"
PACKAGES = {
    "microsoft.windows.sdk.cpp": "e4efe1768ea61f4f999dbef61b09895320629f975f9ceed8290a9633e0c31623",
    "microsoft.windows.sdk.cpp.x64": "f8475cf8654763dd5d5db050b99788ef3ceae4436a2fba8fe4ea3b022c656e19",
}
# package path prefix -> where it goes under Windows Kits/10
LAYOUT = [
    (f"c/Include/{SDK}/", f"Include/{SDK}/"),
    ("c/um/x64/", f"Lib/{SDK}/um/x64/"),
    ("c/ucrt/x64/", f"Lib/{SDK}/ucrt/x64/"),
]

dest = os.path.abspath(sys.argv[1])
kits = os.path.join(dest, "Windows Kits", "10")
stamp = os.path.join(kits, ".bromure-sdk")


def complete():
    return all(os.path.exists(os.path.join(kits, p)) for p in (
        f"Include/{SDK}/um/windows.h", f"Include/{SDK}/ucrt/stdio.h", f"Include/{SDK}/shared/winapifamily.h",
        f"Lib/{SDK}/um/x64/kernel32.lib", f"Lib/{SDK}/ucrt/x64/ucrt.lib"))


if os.path.exists(stamp) and open(stamp).read().strip() == VERSION and complete():
    print(f"Windows SDK {SDK} already in {kits}")
    sys.exit(0)

shutil.rmtree(kits, ignore_errors=True)
cache = os.path.join(dest, ".cache")
os.makedirs(cache, exist_ok=True)
for name, sha in PACKAGES.items():
    path = os.path.join(cache, f"{name}.{VERSION}.nupkg")
    if not os.path.exists(path):
        url = f"https://api.nuget.org/v3-flatcontainer/{name}/{VERSION}/{name}.{VERSION}.nupkg"
        print("downloading", url, flush=True)
        with urllib.request.urlopen(url) as r, open(path + ".part", "wb") as f:
            shutil.copyfileobj(r, f, 1 << 20)
        os.replace(path + ".part", path)
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    if h.hexdigest() != sha:
        os.remove(path)
        sys.exit(f"{name} {VERSION}: SHA-256 {h.hexdigest()}, expected {sha} (removed; run again)")
    print("unpacking", name, flush=True)
    with zipfile.ZipFile(path) as z:
        for info in z.infolist():
            if info.is_dir():
                continue
            for src, dst in LAYOUT:
                if info.filename.startswith(src):
                    out = os.path.join(kits, dst + info.filename[len(src):])
                    os.makedirs(os.path.dirname(out), exist_ok=True)
                    with z.open(info) as i, open(out, "wb") as o:
                        shutil.copyfileobj(i, o, 1 << 20)
                    break

if not complete():
    sys.exit(f"the Windows SDK didn't unpack as expected in {kits}")
open(stamp, "w").write(VERSION + "\n")
shutil.rmtree(cache, ignore_errors=True)
print(f"Windows SDK {SDK} in {kits}")
