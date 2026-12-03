"""Fetches the Windows SDK's headers and import libraries (the desktop's, the
UCRT's) from Microsoft's Visual Studio channel and unpacks them, without
installing anything and without administrator rights (msiexec /a: an
administrative image), into <dest>/Windows Kits/10/{Include,Lib}/<version>.
For a build machine with no Visual Studio (scripts/setup-windows-agent.sh);
scripts/env.sh finds it through WINDOWS_KITS. Every file is checked against
the SHA-256 the channel's manifest gives it.
  python -I fetch-windows-sdk.py <dest> [10.0.22621]
"""
import hashlib, json, os, re, subprocess, sys, urllib.request

dest = os.path.abspath(sys.argv[1])
ver = sys.argv[2] if len(sys.argv) > 2 else "10.0.22621"
kits = os.path.join(dest, "Windows Kits", "10")

def unpacked():
    """The SDK version folder there is, complete, or None."""
    inc = os.path.join(kits, "Include")
    for d in sorted(os.listdir(inc)) if os.path.isdir(inc) else []:
        if d.startswith(ver) and os.path.exists(os.path.join(inc, d, "um", "windows.h")) \
                and os.path.exists(os.path.join(kits, "Lib", d, "ucrt", "x64", "ucrt.lib")) \
                and os.path.exists(os.path.join(kits, "Lib", d, "um", "x64", "kernel32.lib")):
            return d
    return None


if unpacked():
    print(f"Windows SDK {unpacked()} already in {kits}")
    sys.exit(0)

# What the build includes and links (um, shared, winrt, ucrt; x64 libraries).
WANT = [
    "Windows SDK Desktop Headers x64-x86_en-us.msi",
    "Windows SDK Desktop Headers x86-x86_en-us.msi",
    "Windows SDK Desktop Libs x64-x86_en-us.msi",
    "Windows SDK for Windows Store Apps Headers-x86_en-us.msi",
    "Windows SDK for Windows Store Apps Libs-x86_en-us.msi",
    "Universal CRT Headers Libraries and Sources-x86_en-us.msi",
]


def get(url):
    with urllib.request.urlopen(url) as r:
        return r.read()


ch = json.loads(get("https://aka.ms/vs/17/release/channel"))
man = [i for i in ch["channelItems"] if i["id"] == "Microsoft.VisualStudio.Manifests.VisualStudio"][0]
vsman = json.loads(get(man["payloads"][0]["url"]).decode("utf-8"))
sdk_id = ("Win11SDK_" if ver >= "10.0.22000" else "Win10SDK_") + ver
pkg = [p for p in vsman["packages"] if p["id"] == sdk_id]
if not pkg:
    sys.exit(f"no {sdk_id} in Visual Studio's channel")
payloads = {pl["fileName"].replace("\\", "/").split("/")[-1]: pl for pl in pkg[0]["payloads"]}

work = os.path.join(dest, ".sdk-download")
os.makedirs(work, exist_ok=True)


def fetch(name):
    pl = payloads[name]
    path = os.path.join(work, name)
    if not (os.path.exists(path) and os.path.getsize(path) == pl["size"]):
        data = get(pl["url"])
        got = hashlib.sha256(data).hexdigest()
        if got.lower() != pl["sha256"].lower():
            sys.exit(f"{name}: SHA-256 {got}, the manifest says {pl['sha256']}")
        open(path + ".part", "wb").write(data)
        os.replace(path + ".part", path)
    return path


for msi in WANT:
    path = fetch(msi)
    # The cabinets it unpacks from: named in the MSI's Media table.
    for cab in sorted(set(re.findall(rb"[0-9a-f]{32}\.cab", open(path, "rb").read()))):
        fetch(cab.decode())
    print("unpacking", msi, flush=True)
    r = subprocess.run(["msiexec.exe", "/a", path, "/quiet", "/qn", f"TARGETDIR={dest}"])
    if r.returncode:
        sys.exit(f"msiexec /a {msi} failed ({r.returncode})")

# Administrative images leave a copy of each MSI beside what they unpacked.
for f in os.listdir(dest):
    if f.endswith(".msi"):
        os.remove(os.path.join(dest, f))
for f in os.listdir(work):
    os.remove(os.path.join(work, f))
os.rmdir(work)
if not unpacked():
    sys.exit(f"the Windows SDK didn't unpack as expected in {kits}")
print(f"Windows SDK {unpacked()} in {kits}")
