"""Unpacks swift.org's Windows installer (a WiX Burn bundle of MSIs) into a
folder laid out as its per-user install is (<dest>/Toolchains, Runtimes,
Platforms, ...), without running it: no Windows Installer service, which a
Jenkins agent reached by SSH or running as a service can't use (msiexec:
1601). The bundle's own manifest names each package's MSI and cabinets;
each MSI's File, Component and Directory tables say where its files go;
Windows' expand.exe opens the cabinets. Every file's size is checked
against its MSI, every payload's SHA-512 against the bundle's manifest.
  python -I unpack-swift-installer.py <installer.exe> <dest>
Packages: the default install's (the toolchain with assertions, its command
line tools, the debugger and IDE support (whose FoundationXML and
swiftRegexBuilder assemblies swift-package.exe needs), the runtime, the
Windows platform and SDK, resources); not Python or Android's.
"""
import hashlib, os, re, shutil, struct, subprocess, sys, tempfile
import xml.etree.ElementTree as ET

PACKAGES = ["bld.asserts.msi", "cli.asserts.msi", "dbg.asserts.msi", "ide.asserts.msi", "rtl.amd64.msi", "windows.msi", "res.msi"]
EXPAND = os.path.join(os.environ.get("SystemRoot", r"C:\Windows"), "System32", "expand.exe")

exe, dest = sys.argv[1], os.path.abspath(sys.argv[2])
work = tempfile.mkdtemp(prefix="swift-unpack-", dir=os.path.dirname(dest))


def die(msg):
    shutil.rmtree(work, ignore_errors=True)
    sys.exit(f"unpack-swift-installer.py: {msg}")


def expand(cab, out, spec="*"):
    os.makedirs(out, exist_ok=True)
    r = subprocess.run([EXPAND, f"-F:{spec}", cab, out], capture_output=True, text=True)
    if r.returncode:
        die(f"expand {cab}: {r.stdout}{r.stderr}")


# --- The bundle: its containers (cabinets) and its manifest ----------------------
f = open(exe, "rb")
head = f.read(4096)
pe = struct.unpack_from("<I", head, 0x3C)[0]
nsec = struct.unpack_from("<H", head, pe + 6)[0]
sec = pe + 24 + struct.unpack_from("<H", head, pe + 20)[0]
burn = None
for i in range(nsec):
    if head[sec + 40 * i:sec + 40 * i + 8].rstrip(b"\0") == b".wixburn":
        burn = struct.unpack_from("<I", head, sec + 40 * i + 20)[0]
if burn is None:
    die(f"{exe} isn't a Burn bundle")
f.seek(burn)
b = f.read(64)
magic, _ver = struct.unpack_from("<II", b, 0)
if magic != 0x00F14300:
    die("unknown Burn section")
stub, _sum, _sigoff, _sigsize, _fmt, count = struct.unpack_from("<IIIIII", b, 24)
sizes = struct.unpack_from("<" + "I" * count, b, 48)


def container_offsets():
    """Each container's offset: the UX one right after the engine, the
    attached ones after the engine's own signature, back to back."""
    offs = [stub]
    f.seek(stub + sizes[0])
    pos = stub + sizes[0]
    chunk = f.read(1 << 20)
    k = chunk.find(b"MSCF\0\0\0\0")
    if k < 0:
        die("no attached container")
    pos += k
    for s in sizes[1:]:
        offs.append(pos)
        pos += s
    return offs


def copy_out(off, size, path):
    f.seek(off)
    with open(path, "wb") as o:
        left = size
        while left:
            d = f.read(min(left, 1 << 22))
            if not d:
                die("truncated installer")
            o.write(d)
            left -= len(d)


offs = container_offsets()
copy_out(offs[0], sizes[0], os.path.join(work, "ux.cab"))
expand(os.path.join(work, "ux.cab"), os.path.join(work, "ux"))
manifest = ET.parse(os.path.join(work, "ux", "0")).getroot()
ns = {"b": manifest.tag[1:].split("}")[0]} if manifest.tag.startswith("{") else {"b": ""}
q = (lambda t: f"b:{t}") if ns["b"] else (lambda t: t)
containers = {c.get("Id"): int(c.get("AttachedIndex")) for c in manifest.iter() if c.tag.endswith("Container")}
payloads = {p.get("Id"): p for p in manifest.iter() if p.tag.endswith("}Payload") or p.tag == "Payload"}
packages = {p.get("Id"): p for p in manifest.iter() if p.tag.endswith("MsiPackage")}

# The payloads we need, out of their containers.
need = []
for pid in PACKAGES:
    pkg = packages.get(pid)
    if pkg is None:
        die(f"no package {pid} in this installer")
    refs = [r.get("Id") for r in pkg if r.tag.endswith("PayloadRef")]
    need += [pid] + [r for r in refs if r != pid]
by_container = {}
for pid in need:
    p = payloads[pid]
    by_container.setdefault(containers[p.get("Container")], []).append(p)
pay = os.path.join(work, "payloads")
for idx, ps in sorted(by_container.items()):
    cab = os.path.join(work, f"c{idx}.cab")
    copy_out(offs[idx], sizes[idx], cab)
    for p in ps:
        expand(cab, pay, p.get("SourcePath"))
    os.remove(cab)
for pid in need:
    p = payloads[pid]
    src = os.path.join(pay, p.get("SourcePath"))
    h = hashlib.sha512()
    with open(src, "rb") as i:
        for d in iter(lambda: i.read(1 << 22), b""):
            h.update(d)
    if h.hexdigest().upper() != p.get("Hash").upper():
        die(f"{p.get('FilePath')}: SHA-512 mismatch")
    os.replace(src, os.path.join(pay, p.get("FilePath")))


# --- MSI databases (compound files), read directly ---------------------------------
class CFB:
    def __init__(self, path):
        self.d = open(path, "rb").read()
        d = self.d
        if d[:8] != bytes.fromhex("d0cf11e0a1b11ae1"):
            raise ValueError("not a compound file")
        self.ss = 1 << struct.unpack_from("<H", d, 30)[0]
        self.mss = 1 << struct.unpack_from("<H", d, 32)[0]
        nfat, dir1 = struct.unpack_from("<II", d, 44)
        self.cutoff, mf1, nmf, difat1, ndifat = struct.unpack_from("<IIIII", d, 56)
        difat = list(struct.unpack_from("<109I", d, 76))
        s = difat1
        for _ in range(ndifat):
            v = struct.unpack_from(f"<{self.ss // 4}I", self.sector(s))
            difat += v[:-1]
            s = v[-1]
        self.fat = []
        for s in difat[:nfat]:
            self.fat += struct.unpack_from(f"<{self.ss // 4}I", self.sector(s))
        self.minifat = []
        if nmf:
            m = self.chain(mf1)
            self.minifat = list(struct.unpack_from(f"<{len(m) // 4}I", m))
        dirs = self.chain(dir1)
        self.entries = []
        for k in range(len(dirs) // 128):
            e = dirs[k * 128:(k + 1) * 128]
            nl = struct.unpack_from("<H", e, 64)[0]
            name = e[:max(nl - 2, 0)].decode("utf-16-le")
            typ = e[66]
            start, size = struct.unpack_from("<IQ", e, 116)
            self.entries.append((name, typ, start, size))
        root = self.entries[0]
        self.ministream = self.chain(root[2])[:root[3]]

    def sector(self, s):
        o = (s + 1) * self.ss
        return self.d[o:o + self.ss]

    def chain(self, s):
        out = []
        while s < 0xFFFFFFFA:
            out.append(self.sector(s))
            s = self.fat[s]
        return b"".join(out)

    def stream(self, name):
        for n, typ, start, size in self.entries:
            if typ == 2 and n == name:
                if size < self.cutoff:
                    out = []
                    s = start
                    while s < 0xFFFFFFFA:
                        out.append(self.ministream[s * self.mss:(s + 1) * self.mss])
                        s = self.minifat[s]
                    return b"".join(out)[:size]
                return self.chain(start)[:size]
        return None


ALPHA = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz._"


def msi_name(name):
    """A table's (or stream's) name as an MSI stores it in its compound file."""
    out = ["\u4840"] if name.startswith("!") else []
    s = name[1:] if name.startswith("!") else name
    i = 0
    while i < len(s):
        a = ALPHA.find(s[i])
        if a >= 0 and i + 1 < len(s) and ALPHA.find(s[i + 1]) >= 0:
            out.append(chr(0x3800 + a + (ALPHA.find(s[i + 1]) << 6)))
            i += 2
        elif a >= 0:
            out.append(chr(0x4800 + a))
            i += 1
        else:
            out.append(s[i])
            i += 1
    return "".join(out)


class MSI:
    def __init__(self, path):
        self.cf = CFB(path)
        pool = self.cf.stream(msi_name("!_StringPool"))
        data = self.cf.stream(msi_name("!_StringData"))
        w = struct.unpack_from(f"<{len(pool) // 2}H", pool)
        self.ref = 3 if (w[1] & 0x8000) else 2
        self.strings = [None]
        off, i, n = 0, 1, len(w) // 2
        while i < n:
            ln, refs = w[i * 2], w[i * 2 + 1]
            if ln == 0 and refs == 0:
                self.strings.append("")
                i += 1
                continue
            if ln == 0:
                ln = (w[i * 2 + 3] << 16) + w[i * 2 + 2]
                i += 2
            else:
                i += 1
            self.strings.append(data[off:off + ln].decode("utf-8", "replace"))
            off += ln
        cols = self.table_raw("_Columns", [("s", 0), ("i", 2), ("s", 0), ("i", 2)])
        self.schema = {}
        for t, num, name, typ in cols:
            self.schema.setdefault(t, []).append((num, name, typ))

    def table_raw(self, name, cols):
        raw = self.cf.stream(msi_name("!" + name)) or b""
        widths = [self.ref if k == "s" else w for k, w in cols]
        rows = len(raw) // sum(widths) if widths else 0
        out = [[None] * len(cols) for _ in range(rows)]
        off = 0
        for c, (k, w) in enumerate(cols):
            wd = widths[c]
            for r in range(rows):
                v = int.from_bytes(raw[off:off + wd], "little")
                off += wd
                if k == "s":
                    out[r][c] = self.strings[v] if v < len(self.strings) else None
                else:
                    out[r][c] = None if v == 0 else v - (0x8000 if wd == 2 else 0x80000000)
        return out

    def table(self, name):
        cols = sorted(self.schema[name])
        spec = [("s", 0) if (typ & 0x0800) else ("i", 4 if (typ & 0xFF) == 4 else 2) for _, _, typ in cols]
        names = [n for _, n, _ in cols]
        return [dict(zip(names, row)) for row in self.table_raw(name, spec)]


def long_name(n):
    return n.split("|")[-1]


os.makedirs(dest, exist_ok=True)
placed = 0
for pid in PACKAGES:
    msi_path = os.path.join(pay, payloads[pid].get("FilePath"))
    db = MSI(msi_path)
    dirs = {d["Directory"]: d for d in db.table("Directory")}
    memo = {}
    # Folders the install points elsewhere (custom actions that set a
    # directory: types 35 and 51, "[other folder]suffix").
    redirect = {}
    if "CustomAction" in db.schema:
        for ca in db.table("CustomAction"):
            m = re.fullmatch(r"\[([A-Za-z0-9_.]+)\](.*)", ca.get("Target") or "")
            if (ca["Type"] or 0) & 0x3F in (35, 51) and ca["Source"] in dirs and m and m.group(1) in dirs:
                redirect[ca["Source"]] = (m.group(1), m.group(2).strip("\\"))

    def path_of(key):
        """A directory's path, relative to the install root (the per-user
        install's %LOCALAPPDATA%\\Programs\\Swift)."""
        if key in memo:
            return memo[key]
        if key in redirect:
            other, rest = redirect[key]
            memo[key] = os.path.join(path_of(other), rest) if rest else path_of(other)
            return memo[key]
        d = dirs[key]
        parent = d["Directory_Parent"]
        target = d["DefaultDir"].split(":")[0]
        name = "" if target == "." else long_name(target)
        if not parent or parent == key:
            p = ""
        else:
            p = os.path.join(path_of(parent), name) if name else path_of(parent)
        memo[key] = p
        return p

    comps = {c["Component"]: c for c in db.table("Component")}
    files = db.table("File")
    cabs = [os.path.join(pay, payloads[r.get("Id")].get("FilePath")) for r in packages[pid] if
            r.tag.endswith("PayloadRef") and r.get("Id") != pid]
    unpacked = os.path.join(work, "files-" + pid)
    for cab in cabs:
        expand(cab, unpacked)
    for fr in files:
        full = path_of(comps[fr["Component_"]]["Directory_"])
        parts = full.split(os.sep)
        if "Swift" not in parts:
            die(f"{pid}: {fr['File']} outside Swift's folder ({full}); its folders: " +
                "; ".join(f"{k} <- {d['Directory_Parent']} [{d['DefaultDir']}]" for k, d in dirs.items()))
        rel = os.path.join(*parts[parts.index("Swift") + 1:], long_name(fr["FileName"])) \
            if parts.index("Swift") + 1 < len(parts) else long_name(fr["FileName"])
        src = os.path.join(unpacked, fr["File"])
        if not os.path.exists(src):
            die(f"{pid}: {fr['File']} ({rel}) isn't in its cabinets")
        if os.path.getsize(src) != fr["FileSize"]:
            die(f"{pid}: {rel} is {os.path.getsize(src)} bytes, its MSI says {fr['FileSize']}")
        out = os.path.join(dest, rel)
        os.makedirs(os.path.dirname(out), exist_ok=True)
        os.replace(src, out)
        placed += 1
    shutil.rmtree(unpacked, ignore_errors=True)
    print(f"unpacked {pid}: {len(files)} files", flush=True)

shutil.rmtree(work, ignore_errors=True)
print(f"Swift unpacked into {dest} ({placed} files)")
