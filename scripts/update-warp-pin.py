#!/usr/bin/env python3
"""Pin the browser catalog's WARP step to Cloudflare's newest package.

Cloudflare deletes old cloudflare-warp debs from its repository without
notice. A catalog pinned to one 404s, and every new installation (and
every image bake) then fails at postinstall. The weekly browser-image
pipeline runs this before building, so the image it verifies and the
catalog it publishes carry the current WARP.

  python3 -I scripts/update-warp-pin.py [catalog.json]

Reads Cloudflare's bookworm arm64 package index over HTTPS, takes the
newest cloudflare-warp, downloads it, checks its size and sha256 against
the index, and rewrites the version and sha256 in the WARP step. The
step keeps its uuid: images that already applied it are not re-run.
"""

import hashlib
import json
import re
import sys
import urllib.request

REPO = "https://pkg.cloudflareclient.com/"
INDEX = REPO + "dists/bookworm/main/binary-arm64/Packages"
DEFAULT_CATALOG = "Sources/SandboxEngine/Resources/browser-img-catalog.json"
WARP_STEP_UUID = "5dcaa90b-9a32-427f-80b1-877649bd8401"

# Both end up inside a shell command, so they must be this strict.
VERSION_RE = re.compile(r"^[0-9]+(\.[0-9]+){1,3}$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")


def parse_index(text):
    """The cloudflare-warp stanzas of a Debian Packages file."""
    stanzas = []
    for block in re.split(r"\n\s*\n", text):
        fields = {}
        for line in block.splitlines():
            if line[:1] in (" ", "\t") or ":" not in line:
                continue
            key, value = line.split(":", 1)
            fields[key.strip()] = value.strip()
        if fields.get("Package") == "cloudflare-warp":
            stanzas.append(fields)
    return stanzas


def newest(stanzas):
    """The newest valid stanza: version, pool path, sha256, size."""
    candidates = []
    for s in stanzas:
        version, sha, size = s.get("Version", ""), s.get("SHA256", "").lower(), s.get("Size", "")
        filename = f"pool/bookworm/main/c/cloudflare-warp/cloudflare-warp_{version}_arm64.deb"
        if not (VERSION_RE.match(version) and SHA256_RE.match(sha) and size.isdigit()):
            continue
        # The catalog command builds the URL from this layout; a package
        # elsewhere needs a hand edit of the step.
        if s.get("Filename") != filename:
            continue
        candidates.append((tuple(int(p) for p in version.split(".")), version, filename, sha, int(size)))
    if not candidates:
        raise SystemExit("update-warp-pin: no usable cloudflare-warp in " + INDEX)
    _, version, filename, sha, size = max(candidates)
    return version, filename, sha, size


def repin(catalog_text, version, sha):
    """The catalog text with the WARP step moved to version/sha, and the
    version it was on (None when it already had both)."""
    catalog = json.loads(catalog_text)
    step = next((s for s in catalog.get("postinstall", []) if s.get("uuid") == WARP_STEP_UUID), None)
    if step is None:
        raise SystemExit("update-warp-pin: no WARP step " + WARP_STEP_UUID + " in the catalog")
    old_version = re.search(r"cloudflare-warp_([0-9.]+)_arm64\.deb", step["command"])
    old_sha = re.search(r"echo '([0-9a-f]{64})  warp\.deb'", step["command"])
    if not old_version or not old_sha:
        raise SystemExit("update-warp-pin: the WARP step's URL or sha256 pin has an unexpected shape")
    old_version, old_sha = old_version.group(1), old_sha.group(1)
    if old_version == version and old_sha == sha:
        return catalog_text, None
    # Replace in the step only, field by field, so the rest of the file
    # keeps its exact text.
    for key in ("description", "command"):
        value = step[key].replace(old_version, version).replace(old_sha, sha)
        encoded_old, encoded_new = json.dumps(step[key], ensure_ascii=False), json.dumps(value, ensure_ascii=False)
        if catalog_text.count(encoded_old) != 1:
            raise SystemExit(f"update-warp-pin: the WARP step's {key} is not unique in the catalog")
        catalog_text = catalog_text.replace(encoded_old, encoded_new)
    updated = next(s for s in json.loads(catalog_text)["postinstall"] if s.get("uuid") == WARP_STEP_UUID)
    if (updated["command"].count(f"cloudflare-warp_{version}_arm64.deb") != 2
            or f"echo '{sha}  warp.deb'" not in updated["command"]
            or (old_version != version and old_version in updated["command"])
            or (old_sha != sha and old_sha in updated["command"])):
        raise SystemExit("update-warp-pin: rewriting the WARP step did not give the expected command")
    return catalog_text, old_version


def fetch(url, timeout):
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    # Cloudflare's repository refuses Python's default User-Agent (403).
    request = urllib.request.Request(url, headers={"User-Agent": "bromure-image-pipeline"})
    with opener.open(request, timeout=timeout) as response:
        return response.read()


def main():
    path = sys.argv[1] if len(sys.argv) > 1 else DEFAULT_CATALOG
    version, filename, sha, size = newest(parse_index(fetch(INDEX, 60).decode("utf-8")))
    deb = fetch(REPO + filename, 600)
    if len(deb) != size or hashlib.sha256(deb).hexdigest() != sha:
        raise SystemExit(f"update-warp-pin: {filename} does not match the package index")
    with open(path, encoding="utf-8") as f:
        text = f.read()
    text, old_version = repin(text, version, sha)
    if old_version is None:
        print(f"update-warp-pin: WARP {version} is already the newest")
        return
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)
    print(f"update-warp-pin: WARP {old_version} -> {version} (sha256 {sha})")


if __name__ == "__main__":
    main()
