"""Fetches virglrenderer and its runtime for the browser's 3D path on Windows.

The virtio-gpu (Sources/CVirtioGPU) loads libvirglrenderer-1.dll at run time
from BROMURE_VIRGL_DIR or beside bromure-browser.exe. Until it's built from
source here (the macOS recipe pins and patches its own), this takes MSYS2's
UCRT64 builds, whose only other imports are the Universal CRT and KERNEL32:

  virglrenderer 1.3.0, libepoxy 1.5.10, libgcc (libgcc_s_seh-1.dll), libwinpthread

  python win/ACWindows/scripts/fetch-virgl.py <destination directory>

Each package is checked against the SHA-256 below before anything is extracted.
Needs `pip install zstandard`.
"""
import hashlib, io, os, sys, tarfile, urllib.request

REPO = "https://repo.msys2.org/mingw/ucrt64/"
PACKAGES = {
    "mingw-w64-ucrt-x86_64-virglrenderer-1.3.0-1-any.pkg.tar.zst": None,
    "mingw-w64-ucrt-x86_64-libepoxy-1.5.10-7-any.pkg.tar.zst": None,
    "mingw-w64-ucrt-x86_64-libgcc-16.2.0-7-any.pkg.tar.zst": None,
    "mingw-w64-ucrt-x86_64-libwinpthread-14.0.0.r757.g7dceb7d77-1-any.pkg.tar.zst": None,
}
# Pinned digests, filled from a reviewed download (see --print-digests).
PINNED = os.path.join(os.path.dirname(os.path.abspath(__file__)), "virgl-packages.sha256")
WANTED = {"libvirglrenderer-1.dll", "libepoxy-0.dll", "libgcc_s_seh-1.dll", "libwinpthread-1.dll"}


def pinned():
    out = {}
    if os.path.exists(PINNED):
        for line in open(PINNED, encoding="utf-8"):
            parts = line.split()
            if len(parts) == 2:
                out[parts[1]] = parts[0]
    return out


def main():
    import zstandard
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    print_digests = "--print-digests" in sys.argv
    if not args:
        sys.exit(__doc__)
    dest = args[0]
    os.makedirs(dest, exist_ok=True)
    digests = pinned()
    for name in PACKAGES:
        data = urllib.request.urlopen(REPO + name).read()
        digest = hashlib.sha256(data).hexdigest()
        if print_digests:
            print(digest, name)
            continue
        if digests.get(name) != digest:
            sys.exit(f"{name}: sha256 {digest} isn't the pinned one ({digests.get(name)}); not extracting")
        raw = zstandard.ZstdDecompressor().stream_reader(io.BytesIO(data)).read()
        with tarfile.open(fileobj=io.BytesIO(raw)) as t:
            for m in t.getmembers():
                base = os.path.basename(m.name)
                if m.isfile() and base in WANTED:
                    with t.extractfile(m) as f, open(os.path.join(dest, base), "wb") as out:
                        out.write(f.read())
                    print("extracted", base)


if __name__ == "__main__":
    main()
