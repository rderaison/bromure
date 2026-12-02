#!/usr/bin/env bash
# Packages Bromure (web) for Windows: a release build laid out with all it
# runs on (the Swift and MSVC runtimes, the VirGL renderer and its DLLs,
# gvproxy, the guest image's vm-setup), then its installer.
#   win/ACWindows/scripts/package-browser.sh [VERSION]
# Out: win/ACWindows/dist/bromure-browser-x64/ and
#      win/ACWindows/dist/BromureBrowser-<VERSION>-x64-setup.exe
# BROMURE_GVPROXY: the gvproxy.exe to ship (default: Bromure AC's).
# MAKENSIS: makensis.exe (default: NSIS's usual place).
set -euo pipefail
PKG="$(cd "$(dirname "$0")/.." && pwd)"
ROOT="$(cd "$PKG/../.." && pwd)"
VERSION="${1:-0.0.0}"
. "$PKG/scripts/env.sh"
cd "$PKG"

bash scripts/build.sh -c release --product bromure-browser
REL="$PKG/.build/x86_64-unknown-windows-msvc/release"
OUT="$PKG/dist/bromure-browser-x64"
rm -rf "$OUT"
mkdir -p "$OUT/vm-setup"

cp "$REL/bromure-browser.exe" "$REL/bromure-gpu.exe" "$OUT/"
cp "$REL/"*.dll "$OUT/"                       # virglrenderer and its MSYS2 DLLs
RT="$(dirname "$(command -v swiftCore.dll)")"  # the Swift runtime (and the MSVC one beside it)
cp "$RT/"*.dll "$OUT/"
GV="${BROMURE_GVPROXY:-$LOCALAPPDATA/bromure-ac/tools/gvproxy-0.9.1/gvproxy.exe}"
[ -f "$GV" ] || { echo "$(basename "$0"): no gvproxy at $GV (set BROMURE_GVPROXY)" >&2; exit 1; }
cp "$GV" "$OUT/gvproxy.exe"
cp "$PKG/.build/onnxruntime/LICENSE-onnxruntime.txt" "$OUT/"
# What git tracks of the guest's setup (the first run builds the image from it).
git -C "$ROOT" ls-files -z Sources/SandboxEngine/Resources/vm-setup \
  | tar -C "$ROOT" --null -T - -cf - | tar -C "$OUT/vm-setup" --strip-components=4 --no-same-owner -xf -
[ -f "$OUT/vm-setup/setup.sh" ] || { echo "$(basename "$0"): vm-setup didn't copy" >&2; exit 1; }
echo "laid out $OUT ($(find "$OUT" -type f | wc -l) files, $(du -sh "$OUT" | cut -f1))"

MAKENSIS="${MAKENSIS:-/c/Program Files (x86)/NSIS/makensis.exe}"
# From the script's folder: its paths are relative to it.
(cd "$PKG/installer" && "$MAKENSIS" -V2 -DVERSION="$VERSION" BromureBrowser.nsi)
SETUP="BromureBrowser-$VERSION-x64-setup.exe"
# The update feed the app reads (Updater.swift), for the setup's place:
# BROMURE_RELEASE_BASE, default where the feed's default URL is.
BASE="${BROMURE_RELEASE_BASE:-https://dl.bromure.io/releases-browser-windows}"
SUM=$(sha256sum "$PKG/dist/$SETUP" | cut -d' ' -f1)
printf '{"version": "%s", "url": "%s/%s", "sha256": "%s"}\n' "$VERSION" "$BASE" "$SETUP" "$SUM" > "$PKG/dist/latest.json"
ls -la "$PKG/dist/$SETUP" "$PKG/dist/latest.json"
