"""Fetches only the MSVC CRT headers and import libraries (CRT.Headers,
CRT.x64.Desktop, CRT.x64.Store) from Microsoft's Visual Studio channel into
<dest>/VC/Tools/MSVC/<version>/. For a machine whose Visual Studio has the
compiler but not the CRT (vcruntime.h, msvcrt.lib), and no admin rights to
add it. Usage: python -I fetch-msvc-crt.py %LOCALAPPDATA%/BromureToolchain 14.44.35207
"""
import json, sys, urllib.request, zipfile, io, os, re
dest = sys.argv[1]; ver = sys.argv[2]  # e.g. 14.44.35207
def get(u): 
    with urllib.request.urlopen(u) as r: return r.read()
ch = json.loads(get("https://aka.ms/vs/17/release/channel"))
man = [i for i in ch["channelItems"] if i["id"] == "Microsoft.VisualStudio.Manifests.VisualStudio"][0]
vsman = json.loads(get(man["payloads"][0]["url"]))
pk = vsman["packages"]
want = re.compile(r"^Microsoft\.VC\.[\d.]+\.CRT\.(Headers\.base|x64\.Desktop\.base|x64\.Store\.base)$", re.I)
hits = [p for p in pk if want.match(p["id"]) and not p.get("language")]
# pick the version whose payload paths contain our MSVC version
found = 0
for p in hits:
    for pl in p.get("payloads", []):
        data = get(pl["url"])
        z = zipfile.ZipFile(io.BytesIO(data))
        names = [n for n in z.namelist() if n.startswith("Contents/VC/Tools/MSVC/")]
        if not any(n.startswith(f"Contents/VC/Tools/MSVC/{ver}/") for n in names):
            continue
        print("using", p["id"], len(names))
        for n in names:
            if n.endswith("/"): continue
            out = os.path.join(dest, n[len("Contents/"):])
            os.makedirs(os.path.dirname(out), exist_ok=True)
            with open(out, "wb") as f: f.write(z.read(n))
        found += 1
print("packages extracted:", found)
