#!/usr/bin/env bash
# Packages Bromure (web) for Windows: a release build laid out with all it
# runs on (the Swift and MSVC runtimes, the VirGL renderer and its DLLs,
# ONNX Runtime, gvproxy, the guest image's vm-setup), signed, then its
# installer (signed) and the update feed.
#   win/ACWindows/scripts/package-browser.sh [--require-sign] [VERSION]
# Out: win/ACWindows/dist/bromure-browser-x64/,
#      win/ACWindows/dist/BromureBrowser-<VERSION>-x64-setup.exe,
#      win/ACWindows/dist/latest-<VERSION>.json (the update feed, Updater.swift;
#      published as releases-browser-windows/latest.json).
#
# Signing is Bromure Client's and the Sidecar's (web-client/scripts/
# installer-win.sh is the reference): Authenticode with SSL.com eSigner
# through jsign (pinned), by sidecar/scripts/esign.sh. On when all four of
# ESIGNER_USERNAME, ESIGNER_PASSWORD, ESIGNER_CREDENTIAL_ID and
# ESIGNER_TOTP_SECRET are set, off when none is (a warning), an error when
# some are, or with none and --require-sign. Signed: the program and the
# renderer (before NSIS packs them), the uninstaller (before NSIS embeds
# it) and the setup; each then checked by Windows (Get-AuthenticodeSignature:
# valid, timestamped). The updater runs only setups signed by the publisher
# that signed the running program.
#
# BROMURE_GVPROXY: the gvproxy.exe to ship (default: the build's, fetch-gvproxy.py).
# MAKENSIS: makensis.exe (default: NSIS's usual place).
# BROMURE_SIGN_SCRIPT: another signer, `script <file>` (tests).
# BROMURE_SKIP_BUILD=1: the release build there is (re-packaging).
set -euo pipefail
PKG="$(cd "$(dirname "$0")/.." && pwd)"
ROOT="$(cd "$PKG/../.." && pwd)"
require_sign=0
if [ "${1:-}" = "--require-sign" ]; then require_sign=1; shift; fi
VERSION="${1:-0.0.0}"
die() { echo "$(basename "$0"): $*" >&2; exit 1; }
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "VERSION must be X.Y.Z, got '$VERSION'"
. "$PKG/scripts/env.sh"
cd "$PKG"

# --- What signing needs (before the long build) ---------------------------------
JSIGN_VERSION=7.6
JSIGN_SHA256=6cf58aa080e7ff82656f320cff8d4a3bff30408df8766806dcba3740dd839fa5
vars=(ESIGNER_USERNAME ESIGNER_PASSWORD ESIGNER_CREDENTIAL_ID ESIGNER_TOTP_SECRET)
present=0; missing=()
for v in "${vars[@]}"; do if [ -n "${!v:-}" ]; then present=$((present + 1)); else missing+=("$v"); fi; done
[ $present -gt 0 ] && [ $present -lt ${#vars[@]} ] &&
  die "signing is half-configured: ${missing[*]} not set (set all of ${vars[*]}, or none for an unsigned build)"
SIGN="${BROMURE_SIGN_SCRIPT:-}"
if [ -z "$SIGN" ] && [ $present -eq ${#vars[@]} ]; then
  [[ "$ESIGNER_USERNAME" == *"|"* ]] && die "ESIGNER_USERNAME contains '|', which jsign uses to separate it from the password"
  SIGN="$ROOT/sidecar/scripts/esign.sh"
  [ -f "$SIGN" ] || die "$SIGN is missing"
  JAVA="${JAVA:-java}"
  "$JAVA" -version >/dev/null 2>&1 || die "Java doesn't run ($JAVA): set JAVA to a JDK 11+'s java"
  JSIGN_JAR="${JSIGN_JAR:-$LOCALAPPDATA/bromure/cache/jsign-$JSIGN_VERSION.jar}"
  if [ ! -f "$JSIGN_JAR" ]; then
    mkdir -p "$(dirname "$JSIGN_JAR")"
    curl -fsSL -o "$JSIGN_JAR.part" "https://github.com/ebourg/jsign/releases/download/$JSIGN_VERSION/jsign-$JSIGN_VERSION.jar"
    mv "$JSIGN_JAR.part" "$JSIGN_JAR"
  fi
  got=$(sha256sum < "$JSIGN_JAR" | cut -d' ' -f1)
  [ "$got" = "$JSIGN_SHA256" ] || { rm -f "$JSIGN_JAR"; die "jsign $JSIGN_VERSION SHA-256 mismatch ($got); removed"; }
  export JAVA JSIGN_JAR ESIGNER_CREDENTIAL_ID ESIGNER_TOTP_SECRET
  [ -n "${ESIGNER_KEYSTORE:-}" ] && export ESIGNER_KEYSTORE
  trap 'unset JSIGN_STOREPASS' EXIT   # the one secret assembled here
  export JSIGN_STOREPASS="$ESIGNER_USERNAME|$ESIGNER_PASSWORD"
  # Git Bash rewrites variables that look like paths for Windows programs.
  export MSYS2_ENV_CONV_EXCL="JSIGN_STOREPASS;ESIGNER_TOTP_SECRET;ESIGNER_PASSWORD;ESIGNER_USERNAME;ESIGNER_CREDENTIAL_ID${MSYS2_ENV_CONV_EXCL:+;$MSYS2_ENV_CONV_EXCL}"
fi
if [ -z "$SIGN" ]; then
  [ $require_sign -eq 1 ] && die "--require-sign: signing isn't configured (set ${vars[*]})"
  echo "WARNING: unsigned build (no ESIGNER_* credentials): SmartScreen warns on first run, and it never updates" >&2
fi

# Windows' verdict: a valid signature, timestamped (BROMURE_SIGN_SCRIPT's
# test signers are only checked for being there).
verify() {
  local f out_
  f=$(cygpath -w "$1")
  out_=$(BROMURE_SIGNATURE_OF="$f" powershell.exe -NoProfile -NonInteractive -Command \
    '$s = Get-AuthenticodeSignature -LiteralPath $env:BROMURE_SIGNATURE_OF; "$($s.Status)|$([bool]$s.TimeStamperCertificate)|$($s.SignerCertificate.Subject)"' | tr -d '\r')
  if [ -n "${BROMURE_SIGN_SCRIPT:-}" ]; then echo "signed (test signer): $1 [$out_]"; return; fi
  [[ "$out_" == Valid\|True\|* ]] || die "signature check failed: $1 ($out_)"
  echo "verified: $1 (${out_##*|})"
}

# --- Build and lay out ------------------------------------------------------------
[ "${BROMURE_SKIP_BUILD:-}" = 1 ] || bash scripts/build.sh -c release --product bromure-browser
REL="$PKG/.build/x86_64-unknown-windows-msvc/release"
OUT="$PKG/dist/bromure-browser-x64"
# Emptied rather than removed: a copy running from it (its working
# folder) keeps the folder busy.
mkdir -p "$OUT"
find "$OUT" -mindepth 1 -delete
mkdir -p "$OUT/vm-setup"

cp "$REL/bromure-browser.exe" "$REL/bromure-gpu.exe" "$OUT/"
cp "$REL/"*.dll "$OUT/"                       # virglrenderer, ONNX Runtime, WebView2's loader, their DLLs
RT="$(dirname "$(command -v swiftCore.dll)")"  # the Swift runtime (and the MSVC one beside it)
cp "$RT/"*.dll "$OUT/"
GV="${BROMURE_GVPROXY:-$REL/gvproxy.exe}"
[ -f "$GV" ] || die "no gvproxy at $GV (set BROMURE_GVPROXY)"
cp "$GV" "$OUT/gvproxy.exe"
cp "$PKG/.build/onnxruntime/LICENSE-onnxruntime.txt" "$OUT/"
cp "$PKG/.build/webview2/LICENSE-webview2.txt" "$OUT/"
cp -r "$REL/ui" "$OUT/ui"                    # the settings' and launch picker's pages (WebView2)
# What git tracks of the guest's setup (the first run builds the image from it).
git -C "$ROOT" ls-files -z Sources/SandboxEngine/Resources/vm-setup \
  | tar -C "$ROOT" --null -T - -cf - | tar -C "$OUT/vm-setup" --strip-components=4 --no-same-owner -xf -
[ -f "$OUT/vm-setup/setup.sh" ] || die "vm-setup didn't copy"
echo "laid out $OUT ($(find "$OUT" -type f | wc -l) files, $(du -sh "$OUT" | cut -f1))"

# --- Sign the programs, then the installer --------------------------------------
# Ours: the browser and its renderer. The runtimes' DLLs stay as their
# makers signed (or shipped) them.
if [ -n "$SIGN" ]; then
  for f in "$OUT/bromure-browser.exe" "$OUT/bromure-gpu.exe"; do bash "$SIGN" "$f"; verify "$f"; done
fi
MAKENSIS="${MAKENSIS:-/c/Program Files (x86)/NSIS/makensis.exe}"
SETUP="BromureBrowser-$VERSION-x64-setup.exe"
rm -f "$PKG/dist/$SETUP"
# From the script's folder: its paths are relative to it. With a signer,
# NSIS signs the uninstaller before embedding it and the setup once written.
nsis_args=(-V2 -DVERSION="$VERSION")
if [ -n "$SIGN" ]; then
  # makensis runs it through cmd: bash, then the script, as Windows paths.
  nsis_args+=(-DSIGN_SHELL="$(cygpath -w "$(command -v bash)")" -DSIGN_SCRIPT="$(cygpath -w "$SIGN")")
fi
(cd "$PKG/installer" && "$MAKENSIS" "${nsis_args[@]}" BromureBrowser.nsi)
[ -f "$PKG/dist/$SETUP" ] || die "makensis wrote no $SETUP"
[ -n "$SIGN" ] && verify "$PKG/dist/$SETUP"

# --- The update feed, last (it names the signed bytes) ----------------------------
# BROMURE_RELEASE_BASE: where the setup is published (the feed's default URL's place).
BASE="${BROMURE_RELEASE_BASE:-https://dl.bromure.io/releases-browser-windows}"
SUM=$(sha256sum < "$PKG/dist/$SETUP" | cut -d' ' -f1)
printf '{"version": "%s", "url": "%s/%s", "sha256": "%s"}\n' "$VERSION" "$BASE" "$SETUP" "$SUM" > "$PKG/dist/latest-$VERSION.json"
ls -la "$PKG/dist/$SETUP" "$PKG/dist/latest-$VERSION.json"
