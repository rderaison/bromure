#!/usr/bin/env bash
# Publishes a baked, verified Windows browser image (amd64) to the CDN the
# app downloads from on its first run (ImageDownload.swift):
#
#   https://dl.bromure.io/browser-images-amd64/img-catalog.json   (signed, 1 s TTL)
#   https://dl.bromure.io/browser-images-amd64/<uuid>/{base.vhdx,vmlinuz,initrd}.gz
#
#   win/ACWindows/scripts/publish-browser-image.sh <image dir> <staging dir>
#
# The steps, as macOS's scripts/publish-browser-image.sh:
#   1. Stage: gzip the disk and boot files, write the catalog signed with the
#      Sparkle key (make-browser-catalog.py; this channel's domain separator).
#   2. Learn the previous image's uuid from the live catalog (to retire it).
#   3. Upload the artifacts (immutable per uuid), then the catalog (1 s TTL):
#      the catalog must never name a file that isn't there yet.
#   4. Smoke-test the origin (fails fast), then poll the CDN for up to an
#      hour until it serves the new catalog, and check every artifact.
#   5. Only then delete the previous image's objects.
#
# Environment:
#   DRY_RUN=true        stage an UNSIGNED preview, upload and delete nothing
#   KEEP_PREVIOUS=true  keep the previous image's objects
#   SPARKLE_PRIVATE_KEY the catalog signing key (not needed for DRY_RUN)
#   DO_SPACES_KEY / DO_SPACES_SECRET / DO_SPACES_ENDPOINT / DO_SPACES_REGION /
#   DO_SPACES_BUCKET / DO_SPACES_PUBLIC_BASE  (tools/spaces-put.mjs)
# Run from the repository's root; tools/ needs its npm ci (the pipeline's).
set -euo pipefail

img="${1:?usage: publish-browser-image.sh <image dir> <staging dir>}"
staging="${2:?usage: publish-browser-image.sh <image dir> <staging dir>}"
PREFIX=browser-images-amd64
ROOT=$(pwd)   # the repository: tools/ is used from inside the staging directory
enabled() { case "${1:-}" in 1|true|TRUE|yes) return 0;; *) return 1;; esac; }
win() { cygpath -w "$1" 2>/dev/null || printf '%s' "$1"; }
# Git for Windows' bash has `python`; a Linux agent (Jenkinsfile.browser-image-amd64) python3.
PY="${PYTHON:-$(command -v python || command -v python3 || echo python)}"

# --- 1. Stage ---------------------------------------------------------------
rm -rf "$staging"
if enabled "${DRY_RUN:-}"; then
    echo "=== DRY_RUN: staging an UNSIGNED preview ==="
    SPARKLE_PRIVATE_KEY= "$PY" -I "$ROOT/win/ACWindows/scripts/make-browser-catalog.py" "$(win "$img")" "$(win "$staging")" --allow-unsigned
else
    [ -n "${SPARKLE_PRIVATE_KEY:-}" ] || { echo "ERROR: SPARKLE_PRIVATE_KEY is required to publish"; exit 1; }
    "$PY" -I "$ROOT/win/ACWindows/scripts/make-browser-catalog.py" "$(win "$img")" "$(win "$staging")"
fi
CATALOG="$staging/$PREFIX/img-catalog.json"
UUID=$("$PY" -I -c "import json,sys; print(json.load(open(sys.argv[1]))['image']['uuid'])" "$(win "$CATALOG")")
KEYS=("$PREFIX/$UUID/base.vhdx.gz" "$PREFIX/$UUID/vmlinuz.gz" "$PREFIX/$UUID/initrd.gz")
for k in "${KEYS[@]}"; do [ -s "$staging/$k" ] || { echo "ERROR: $k wasn't staged"; exit 1; }; done
ls -l "$staging/$PREFIX/$UUID"
if enabled "${DRY_RUN:-}"; then
    echo "=== DRY_RUN: staged $UUID; nothing uploaded or deleted ==="
    exit 0
fi

catalog_uuid() {  # url -> the catalog's image uuid, or nothing
    curl -fsSL -H 'Cache-Control: no-cache' "$1" 2>/dev/null \
        | "$PY" -I -c "import json,sys
try: print(json.load(sys.stdin)['image']['uuid'], end='')
except Exception: pass" || true
}
put() { node "$ROOT/tools/spaces-put.mjs" "$@"; }

# --- 2. The previous image --------------------------------------------------
PREV_UUID=$(catalog_uuid "$DO_SPACES_PUBLIC_BASE/$PREFIX/img-catalog.json")
echo "previous image: ${PREV_UUID:-<none>}"

# --- 3. Upload: artifacts first, the catalog last ---------------------------
cd "$staging"
for k in "${KEYS[@]}"; do
    echo "=== Uploading $k ==="
    put "$k" "$k" application/gzip
done
echo "=== Uploading the catalog (1 s TTL) ==="
put "$PREFIX/img-catalog.json" "$PREFIX/img-catalog.json" application/json "public, max-age=1, must-revalidate"
cd - >/dev/null

# --- 4. Smoke tests -----------------------------------------------------------
ORIGIN_BASE="https://${DO_SPACES_BUCKET}.${DO_SPACES_ENDPOINT#https://}"
[ "$(catalog_uuid "$ORIGIN_BASE/$PREFIX/img-catalog.json")" = "$UUID" ] \
    || { echo "ERROR: the origin doesn't serve the new catalog"; exit 1; }
for k in "${KEYS[@]}"; do
    curl -fsSIL "$ORIGIN_BASE/$k" >/dev/null || { echo "ERROR: $k isn't at the origin"; exit 1; }
done
echo "origin OK"
ok=""
for i in $(seq 1 120); do   # x 30 s = 1 hour
    live=$(catalog_uuid "$DO_SPACES_PUBLIC_BASE/$PREFIX/img-catalog.json")
    if [ "$live" = "$UUID" ]; then ok=1; break; fi
    echo "  the CDN still serves '${live:-<empty>}' (attempt $i/120); retrying in 30 s"
    sleep 30
done
[ -n "$ok" ] || { echo "ERROR: the CDN still serves the old catalog after an hour"; exit 1; }
for k in "${KEYS[@]}"; do
    curl -fsSIL "$DO_SPACES_PUBLIC_BASE/$k" >/dev/null || { echo "ERROR: $k isn't on the CDN"; exit 1; }
done
echo "CDN OK"

# --- 5. Retire the previous image --------------------------------------------
if enabled "${KEEP_PREVIOUS:-}"; then
    echo "=== KEEP_PREVIOUS: leaving ${PREV_UUID:-<none>} in place ==="
elif [ -n "$PREV_UUID" ] && [ "$PREV_UUID" != "$UUID" ]; then
    echo "=== Deleting the previous image ($PREFIX/$PREV_UUID/) ==="
    node "$ROOT/tools/spaces-delete.mjs" --prefix "$PREFIX/$PREV_UUID/"
fi
echo "published browser image $UUID: $DO_SPACES_PUBLIC_BASE/$PREFIX/img-catalog.json"
