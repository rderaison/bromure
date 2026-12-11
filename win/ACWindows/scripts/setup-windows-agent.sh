#!/usr/bin/env bash
# Sets up a Windows build machine (a Jenkins agent: Jenkinsfile.browser-windows'
# Agent setup stage runs it each time) with all that building, signing and
# publishing Bromure (web) for Windows needs, in one folder, as the account it
# runs as: no administrator rights, no Visual Studio, nothing installed
# machine-wide. Pinned versions, each download checked against its SHA-256;
# what's there already is kept, so re-running it is quick and harmless.
#
#   bash win/ACWindows/scripts/setup-windows-agent.sh [--sign] [--push]
#
# BROMURE_TOOLS: the folder (default C:\bromure-tools; short, for Windows'
# path limits). Into it:
#   swift/     Swift (swift.org's installer, unpacked)    the build
#   python/    Python (NuGet's python package)            the build's scripts
#   nsis/      NSIS (its zip)                              the installer
#   msys64/    MSYS2, with UCRT64 gcc, meson, ninja        the VirGL renderer
#   sdk/       the Windows SDK's headers and libraries     (fetch-windows-sdk.py: NuGet's)
#   msvc/      the MSVC CRT's headers and libraries        (fetch-msvc-crt.py)
#   jre/       Temurin's Java runtime (--sign)             jsign
#   node/      Node.js (--push)                            the upload tools
#   tools.env  their paths, for scripts/env.sh (which reads it when
#              BROMURE_TOOLS is set) and the job's steps
# Nothing runs an installer (no msiexec: the Windows Installer service is out
# of reach of an agent reached by SSH or running as a service), nothing is
# written outside the folder.
set -euo pipefail
PKG="$(cd "$(dirname "$0")/.." && pwd)"
sign=0; push=0
for a in "$@"; do
  case "$a" in
    --sign) sign=1 ;;
    --push) push=1 ;;
    *) echo "usage: setup-windows-agent.sh [--sign] [--push]" >&2; exit 2 ;;
  esac
done
T="$(cygpath -u "${BROMURE_TOOLS:-C:\\bromure-tools}")"
mkdir -p "$T/cache"
say() { echo "== $*"; }
die() { echo "setup-windows-agent.sh: $*" >&2; exit 1; }
TAR=/c/Windows/System32/tar.exe   # Windows' bsdtar: zips too (Git's tar doesn't)

SWIFT_VERSION=6.4.3
SWIFT_UNPACK=2   # unpack-swift-installer.py's package set: bumped when it changes (re-unpacks)
SWIFT_URL=https://download.swift.org/swift-$SWIFT_VERSION-release/windows10/swift-$SWIFT_VERSION-RELEASE/swift-$SWIFT_VERSION-RELEASE-windows10.exe
SWIFT_SHA256=a4f1369833f77de28dbac998c8debe1c1d6044410dc6380238ae61a0d7ce5f77
PYTHON_VERSION=3.14.10
PYTHON_URL=https://api.nuget.org/v3-flatcontainer/python/$PYTHON_VERSION/python.$PYTHON_VERSION.nupkg
PYTHON_SHA256=f54ba67c9951c3d773ea47d2bb095150c037c399f0423a968bcda22809241784
NSIS_VERSION=3.11
NSIS_URL="https://downloads.sourceforge.net/project/nsis/NSIS%203/$NSIS_VERSION/nsis-$NSIS_VERSION.zip"
NSIS_SHA256=c7d27f780ddb6cffb4730138cd1591e841f4b7edb155856901cdf5f214394fa1
MSYS2_DATE=20261120
MSYS2_URL=https://github.com/msys2/msys2-installer/releases/download/${MSYS2_DATE:0:4}-${MSYS2_DATE:4:2}-${MSYS2_DATE:6:2}/msys2-base-x86_64-$MSYS2_DATE.sfx.exe
MSYS2_SHA256=4f6dadfdb2c9be5fc1938e30b635cb72bb4344c35e8b6fd225bc3250fcab5897
MSYS2_PACKAGES="mingw-w64-ucrt-x86_64-gcc mingw-w64-ucrt-x86_64-meson mingw-w64-ucrt-x86_64-ninja mingw-w64-ucrt-x86_64-pkgconf mingw-w64-ucrt-x86_64-python-yaml"
MSVC_CRT_VERSION=14.44.35207
JRE_VERSION=21.0.13.1+2
JRE_URL="https://github.com/adoptium/temurin21-binaries/releases/download/jdk-${JRE_VERSION/+/%2B}/OpenJDK21U-jre_x64_windows_hotspot_${JRE_VERSION/+/_}.zip"
JRE_SHA256=e15ee1e54a5a3b38027a09cedfa87bc3348d7dd3ce50866dd3d9671d7fffc6c1
NODE_VERSION=22.23.5
NODE_URL=https://nodejs.org/dist/v$NODE_VERSION/node-v$NODE_VERSION-win-x64.zip
NODE_SHA256=4a191082e9706866830379d577d2cc8a50c776fcd9436a8d061b063ed0d9a0e3

# A pinned download into the cache, checked (a bad one is removed): its
# path in FETCHED.
fetch() {
  local url="$1" sha="$2" out="$T/cache/$3"
  if [ ! -f "$out" ]; then
    echo "downloading $url"
    curl -fsSL --retry 3 --retry-delay 5 -o "$out.part" "$url" || die "download failed: $url"
    mv "$out.part" "$out"
  fi
  local got
  got=$(sha256sum < "$out" | cut -d' ' -f1)
  [ "$got" = "$sha" ] || { rm -f "$out"; die "$3: SHA-256 $got, expected $sha (removed; run again)"; }
  FETCHED="$out"
}

# A zip unpacked into $T/<dir> (whole, or the one folder it holds), marked
# with its version once complete.
unzip_to() {
  local zip="$1" dir="$2" version="$3"
  [ "$(cat "$T/$dir/.version" 2>/dev/null)" = "$version" ] && return 0
  rm -rf "${T:?}/$dir" "${T:?}/$dir.tmp"
  mkdir -p "$T/$dir.tmp"
  "$TAR" -xf "$(cygpath -w "$zip")" -C "$(cygpath -w "$T/$dir.tmp")"
  local inner
  inner=$(find "$T/$dir.tmp" -mindepth 1 -maxdepth 1)
  if [ "$(echo "$inner" | wc -l)" = 1 ] && [ -d "$inner" ]; then
    mv "$inner" "$T/$dir"; rmdir "$T/$dir.tmp"
  else
    mv "$T/$dir.tmp" "$T/$dir"
  fi
  echo "$version" > "$T/$dir/.version"
}

# --- Python -------------------------------------------------------------------
say "Python $PYTHON_VERSION"
if [ "$(cat "$T/python/.version" 2>/dev/null)" != "$PYTHON_VERSION" ]; then
  fetch "$PYTHON_URL" "$PYTHON_SHA256" "python-$PYTHON_VERSION.nupkg"
  rm -rf "${T:?}/python.pkg"
  unzip_to "$FETCHED" python.pkg "$PYTHON_VERSION"
  rm -rf "${T:?}/python"
  mv "$T/python.pkg/tools" "$T/python"
  rm -rf "${T:?}/python.pkg"
  echo "$PYTHON_VERSION" > "$T/python/.version"
fi
PY="$T/python/python.exe"
"$PY" --version

# --- NSIS ---------------------------------------------------------------------
say "NSIS $NSIS_VERSION"
if [ "$(cat "$T/nsis/.version" 2>/dev/null)" != "$NSIS_VERSION" ]; then
  fetch "$NSIS_URL" "$NSIS_SHA256" "nsis-$NSIS_VERSION.zip"
  unzip_to "$FETCHED" nsis "$NSIS_VERSION"
fi
"$T/nsis/makensis.exe" -VERSION; echo

# --- The Windows SDK and the MSVC CRT (headers and libraries only) ---------------
say "Windows SDK (its NuGet packages)"
"$PY" -I "$PKG/scripts/fetch-windows-sdk.py" "$(cygpath -w "$T/sdk")"
say "MSVC CRT $MSVC_CRT_VERSION"
crt="$T/msvc/VC/Tools/MSVC/$MSVC_CRT_VERSION"
if [ ! -f "$crt/include/vcruntime.h" ] || [ ! -f "$crt/lib/x64/msvcrt.lib" ]; then
  rm -rf "${T:?}/msvc"
  "$PY" -I "$PKG/scripts/fetch-msvc-crt.py" "$(cygpath -w "$T/msvc")" "$MSVC_CRT_VERSION"
  [ -f "$crt/include/vcruntime.h" ] && [ -f "$crt/lib/x64/msvcrt.lib" ] \
    || die "the MSVC CRT $MSVC_CRT_VERSION isn't in Visual Studio's channel any more: update MSVC_CRT_VERSION"
fi
echo "MSVC CRT in $crt"

# --- MSYS2's UCRT64 toolchain ---------------------------------------------------
say "MSYS2 ($MSYS2_DATE) with UCRT64 gcc, meson, ninja"
M="$T/msys64"
if [ ! -f "$M/.base-$MSYS2_DATE" ]; then
  fetch "$MSYS2_URL" "$MSYS2_SHA256" "msys2-base-$MSYS2_DATE.sfx.exe"
  rm -rf "${M:?}"
  "$FETCHED" -y -o"$(cygpath -w "$T")" >/dev/null
  [ -x "$M/usr/bin/bash.exe" ] || die "MSYS2 didn't unpack into $M"
  touch "$M/.base-$MSYS2_DATE"
fi
# MSYS2's own shell, in an environment of its own (not this Git Bash's).
msys() {
  env -i SYSTEMROOT="$SYSTEMROOT" WINDIR="$WINDIR" COMSPEC="$COMSPEC" USERNAME="${USERNAME:-builder}" \
    USERPROFILE="$USERPROFILE" TEMP="$TEMP" TMP="$TMP" LOCALAPPDATA="$LOCALAPPDATA" APPDATA="$APPDATA" \
    PATH="/c/Windows/System32" MSYSTEM=MSYS CHERE_INVOKING=1 MSYS2_PATH_TYPE=minimal \
    "$M/usr/bin/bash.exe" -lc "$1"
}
want_pkgs="$MSYS2_PACKAGES"
if [ "$(cat "$M/.packages" 2>/dev/null)" != "$want_pkgs" ] || \
   [ ! -x "$M/ucrt64/bin/gcc.exe" ] || [ ! -x "$M/ucrt64/bin/meson.exe" ] || [ ! -x "$M/ucrt64/bin/ninja.exe" ]; then
  msys 'true'   # first start: the keyring
  # The core first (it may end its own shell), then the rest, then ours.
  msys 'pacman -Syuu --noconfirm --noprogressbar' || true
  msys 'pacman -Syuu --noconfirm --noprogressbar'
  msys "pacman -S --needed --noconfirm --noprogressbar $want_pkgs"
  [ -x "$M/ucrt64/bin/gcc.exe" ] && [ -x "$M/ucrt64/bin/meson.exe" ] && [ -x "$M/ucrt64/bin/ninja.exe" ] \
    || die "MSYS2's packages didn't install"
  echo "$want_pkgs" > "$M/.packages"
fi
"$M/ucrt64/bin/gcc.exe" --version | head -1

# --- Java (signing) and Node.js (publishing) --------------------------------------
if [ $sign = 1 ]; then
  say "Java runtime $JRE_VERSION"
  if [ "$(cat "$T/jre/.version" 2>/dev/null)" != "$JRE_VERSION" ]; then
    fetch "$JRE_URL" "$JRE_SHA256" "jre-$JRE_VERSION.zip"
    unzip_to "$FETCHED" jre "$JRE_VERSION"
  fi
  "$T/jre/bin/java.exe" -version 2>&1 | head -1
fi
if [ $push = 1 ]; then
  say "Node.js $NODE_VERSION"
  if [ "$(cat "$T/node/.version" 2>/dev/null)" != "$NODE_VERSION" ]; then
    fetch "$NODE_URL" "$NODE_SHA256" "node-$NODE_VERSION.zip"
    unzip_to "$FETCHED" node "$NODE_VERSION"
  fi
  "$T/node/node.exe" --version
fi

# --- Swift --------------------------------------------------------------------
say "Swift $SWIFT_VERSION"
# swift.org's installer, unpacked rather than run (unpack-swift-installer.py):
# its MSIs need the Windows Installer service, which an agent reached by SSH
# or running as a service can't use (msiexec: 1601).
SR="$T/swift"
if [ "$(cat "$SR/.version" 2>/dev/null)" != "$SWIFT_VERSION/$SWIFT_UNPACK" ] || \
   ! ls "$SR/Toolchains/$SWIFT_VERSION"*/usr/bin/swift.exe >/dev/null 2>&1; then
  fetch "$SWIFT_URL" "$SWIFT_SHA256" "swift-$SWIFT_VERSION.exe"; exe="$FETCHED"
  echo "unpacking Swift $SWIFT_VERSION (a few minutes)"
  rm -rf "${SR:?}"
  "$PY" -I "$PKG/scripts/unpack-swift-installer.py" "$(cygpath -w "$exe")" "$(cygpath -w "$SR")"
  ls "$SR/Toolchains/$SWIFT_VERSION"*/usr/bin/swift.exe >/dev/null 2>&1 || die "Swift didn't unpack into $SR"
  echo "$SWIFT_VERSION/$SWIFT_UNPACK" > "$SR/.version"
  rm -f "$exe"   # 2 GB
fi
echo "Swift in $SR"

# --- tools.env --------------------------------------------------------------------
{
  echo "# Written by setup-windows-agent.sh: the build's tools in $T."
  echo "export SWIFT_ROOT='$SR'"
  echo "export WINDOWS_KITS='$(cygpath -w "$T/sdk/Windows Kits/10")'"
  echo "export VCToolsInstallDir='$(cygpath -w "$crt")\\'"
  echo "export MSYS2_ROOT='$M'"
  echo "export MAKENSIS='$T/nsis/makensis.exe'"
  p="$T/python:$T/python/Scripts"
  [ -x "$T/jre/bin/java.exe" ] && { echo "export JAVA='$T/jre/bin/java.exe'"; p="$p:$T/jre/bin"; }
  [ -x "$T/node/node.exe" ] && p="$p:$T/node"
  echo "case \":\$PATH:\" in *\":$T/python:\"*) ;; *) export PATH=\"$p:\$PATH\" ;; esac"
} > "$T/tools.env.part"
mv "$T/tools.env.part" "$T/tools.env"
. "$T/tools.env"
. "$PKG/scripts/env.sh"
swift --version 2>&1 | head -1
echo "agent ready: tools in $T (tools.env)"
