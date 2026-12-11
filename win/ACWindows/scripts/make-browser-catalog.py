"""Stages a baked Windows browser image for the CDN, in macOS's browser
catalog format (Sources/SandboxEngine/ImageCatalog.swift) on its own channel,
beside macOS's (browser-images/img-catalog.json, browser-images/<uuid>/):

  browser-images/img-catalog-amd64.json
  browser-images/<uuid>/amd64/base.vhdx.gz   (the VHDX the app boots)
  browser-images/<uuid>/amd64/vmlinuz.gz
  browser-images/<uuid>/amd64/initrd.gz

The catalog is signed like macOS's (tools/make-img-catalog.mjs): Ed25519
over ImageCatalog.signingPayload with this channel's domain separator, by
the Sparkle key (SPARKLE_PRIVATE_KEY: base64 of the 32-byte seed, or of
seed + public key), through openssl. --allow-unsigned for local tests
only: clients refuse an unsigned catalog unless BROMURE_IMAGE_CATALOG_BASE
points them elsewhere.

  python -I make-browser-catalog.py <image dir> <staging dir> [--allow-unsigned]

Uploading the staging directory is the publisher's (tools/spaces-put.mjs,
as scripts/publish-browser-image.sh does), catalog last.
"""
import base64, datetime, gzip, hashlib, json, os, shutil, subprocess, sys, tempfile, uuid

MAGIC = "bromure-browser-amd64-img-catalog-v1"
PREFIX = "browser-images"
CATALOG = "img-catalog-amd64.json"


def gz(src, dst):
    """gzip src into dst; (sha256 of dst, its size, src's size)."""
    with open(src, "rb") as i, gzip.open(dst, "wb", compresslevel=6) as o:
        shutil.copyfileobj(i, o, 4 << 20)
    h = hashlib.sha256()
    with open(dst, "rb") as f:
        for b in iter(lambda: f.read(4 << 20), b""):
            h.update(b)
    return h.hexdigest(), os.path.getsize(dst), os.path.getsize(src)


def b64(s):
    return base64.b64encode(s.encode()).decode()


def payload(cat, signed_at):
    """ImageCatalog.signingPayload(signedAt:magic:), byte for byte."""
    im = cat["image"]
    lines = [MAGIC, f"signedAt={signed_at}", f"formatVersion={cat['formatVersion']}",
             f"image.uuid={im['uuid']}", f"image.version={im['version']}",
             f"image.description.b64={b64(im['description'])}", f"image.builtAt={im.get('builtAt') or ''}",
             f"image.disk.path={im['disk']['path']}", f"image.disk.sha256={im['disk']['sha256'].lower()}",
             f"image.disk.compressedBytes={im['disk']['compressedBytes']}",
             f"image.disk.uncompressedBytes={im['disk']['uncompressedBytes']}",
             f"image.disk.compression={im['disk']['compression']}"]
    for f in sorted(im.get("boot") or [], key=lambda f: f["name"]):
        n = f["name"]
        lines += [f"boot.{n}.path={f['path']}", f"boot.{n}.sha256={f['sha256'].lower()}",
                  f"boot.{n}.compressedBytes={f['compressedBytes']}",
                  f"boot.{n}.uncompressedBytes={f['uncompressedBytes']}", f"boot.{n}.compression={f['compression']}"]
    return "\n".join(lines).encode()   # no postinstall steps on this channel


def sign(data, key_b64):
    """Ed25519 over data with the base64 seed (or seed + public key), by openssl."""
    raw = base64.b64decode(key_b64)
    if len(raw) not in (32, 64):
        sys.exit("make-browser-catalog: SPARKLE_PRIVATE_KEY must decode to 32 or 64 bytes")
    # PKCS#8 for an Ed25519 seed: a fixed prefix, then the 32 bytes.
    der = bytes.fromhex("302e020100300506032b657004220420") + raw[:32]
    with tempfile.TemporaryDirectory() as d:
        key, msg = os.path.join(d, "k.der"), os.path.join(d, "m")
        with open(key, "wb") as f:
            f.write(der)
        with open(msg, "wb") as f:
            f.write(data)
        sig = subprocess.run(["openssl", "pkeyutl", "-sign", "-rawin", "-keyform", "DER", "-inkey", key, "-in", msg],
                             check=True, capture_output=True).stdout
    return base64.b64encode(sig).decode()


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    unsigned = "--allow-unsigned" in sys.argv
    if len(args) != 2:
        sys.exit(__doc__)
    image, staging = args
    for f in ("base.vhdx", "vmlinuz", "initrd.img", "image-version"):
        if not os.path.isfile(os.path.join(image, f)):
            sys.exit(f"make-browser-catalog: {image} has no {f}")
    # Google Chrome and Cloudflare WARP aren't ours to distribute: each PC adds
    # them to its own copy (ImagePersonalize.swift, which leaves this stamp).
    if os.path.exists(os.path.join(image, "personalized")):
        sys.exit(f"make-browser-catalog: {image} was personalized (Google Chrome, Cloudflare WARP): never published")
    key = os.environ.get("SPARKLE_PRIVATE_KEY")
    if not key and not unsigned:
        sys.exit("make-browser-catalog: SPARKLE_PRIVATE_KEY is required (or --allow-unsigned for local tests)")
    u = str(uuid.uuid4())
    art = f"{PREFIX}/{u}/amd64"
    out = os.path.join(staging, PREFIX, u, "amd64")
    os.makedirs(out, exist_ok=True)
    print("compressing the disk...", flush=True)
    dsha, dz, draw = gz(os.path.join(image, "base.vhdx"), os.path.join(out, "base.vhdx.gz"))
    boot = []
    for name, src, dst in (("vmlinuz", "vmlinuz", "vmlinuz.gz"), ("initrd", "initrd.img", "initrd.gz")):
        s, z, r = gz(os.path.join(image, src), os.path.join(out, dst))
        boot.append({"name": name, "path": f"{art}/{dst}", "sha256": s, "compressedBytes": z,
                     "uncompressedBytes": r, "compression": "gzip"})
    version = open(os.path.join(image, "image-version")).read().strip()
    now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    cat = {"formatVersion": 1, "postinstall": [],
           "image": {"uuid": u, "version": version, "description": "Ubuntu 24.04 + Chromium (amd64)", "builtAt": now,
                     "disk": {"path": f"{art}/base.vhdx.gz", "sha256": dsha, "compressedBytes": dz,
                              "uncompressedBytes": draw, "compression": "gzip"},
                     "boot": boot}}
    if key:
        cat["signature"] = {"signedAt": now, "edSignature": sign(payload(cat, now), key)}
    with open(os.path.join(staging, PREFIX, CATALOG), "w", encoding="utf-8") as f:
        json.dump(cat, f, indent=2)
    print(f"staged {u} ({'signed' if key else 'UNSIGNED'}) in {os.path.join(staging, PREFIX)}")


if __name__ == "__main__":
    main()
