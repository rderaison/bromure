#!/usr/bin/env bash
# Builds the browser's VirGL renderer from source (macOS builds its own,
# pinned and patched, in tools/gpu/build-renderer-probe.sh): upstream
# virglrenderer and libepoxy at pinned commits, with MSYS2's UCRT64
# toolchain (gcc, meson, ninja), into <out> (default .build/virgl) with the
# two runtime DLLs gcc's code needs. The same versions MSYS2 ships as
# binaries (scripts/fetch-virgl.py, the fallback without MSYS2).
#   win/ACWindows/scripts/build-virgl.sh [out]
# MSYS2_ROOT: MSYS2's directory (default C:\msys64).
set -euo pipefail
PKG="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$PKG/.build/virgl}"
SRC="$PKG/.build/virgl-src"
MSYS="${MSYS2_ROOT:-/c/msys64}"

VIRGL_REPO=https://gitlab.freedesktop.org/virgl/virglrenderer.git
VIRGL_REV=ca50e008863837e094747a69974dde3ae148aeaa   # virglrenderer-1.3.0
EPOXY_REPO=https://github.com/anholt/libepoxy.git
EPOXY_REV=c84bc9459357a40e46e2fec0408d04fbdde2c973   # 1.5.10

[ -x "$MSYS/ucrt64/bin/gcc.exe" ] && [ -x "$MSYS/ucrt64/bin/meson.exe" ] || {
  echo "$(basename "$0"): needs MSYS2's UCRT64 gcc and meson in $MSYS (pacman -S mingw-w64-ucrt-x86_64-{gcc,meson,ninja,pkgconf})" >&2
  exit 1
}

# A checkout at exactly the pinned commit, clean (it's what gets built).
checkout() {
  local dir="$1" repo="$2" rev="$3"
  if [ ! -d "$dir/.git" ]; then
    rm -rf "$dir"
    git init -q "$dir"
    git -C "$dir" remote add origin "$repo"
  fi
  if [ "$(git -C "$dir" rev-parse HEAD 2>/dev/null)" != "$rev" ]; then
    git -C "$dir" fetch -q --depth 1 origin "$rev"
    git -C "$dir" checkout -q --detach "$rev"
  fi
  [ "$(git -C "$dir" rev-parse HEAD)" = "$rev" ] || { echo "$(basename "$0"): $dir isn't at $rev" >&2; exit 1; }
  git -C "$dir" diff --quiet || { echo "$(basename "$0"): $dir has local changes" >&2; exit 1; }
}
mkdir -p "$SRC"
checkout "$SRC/libepoxy" "$EPOXY_REPO" "$EPOXY_REV"
# virglrenderer with MSYS2's Windows patches (patches/virglrenderer, from
# MINGW-packages' mingw-w64-virglrenderer), applied once and nothing else.
if [ "$(git -C "$SRC/virglrenderer" rev-parse HEAD 2>/dev/null)" = "$VIRGL_REV" ]; then
  git -C "$SRC/virglrenderer" checkout -q -- .  # back to the pinned tree: the patches go on again
fi
checkout "$SRC/virglrenderer" "$VIRGL_REPO" "$VIRGL_REV"
# With LF line ends: a checkout made with core.autocrlf (Git for Windows'
# default) has them in CRLF, which git apply rejects (.gitattributes keeps
# them LF, for checkouts made since).
for p in "$PKG"/patches/virglrenderer/*.patch; do
  tr -d '\r' < "$p" | git -C "$SRC/virglrenderer" apply --check -
  tr -d '\r' < "$p" | git -C "$SRC/virglrenderer" apply -
done
# Hardware video decoding: its Windows backend (003-video-windows.patch builds it).
cp "$PKG/gpu-worker/virgl_video_mf.c" "$SRC/virglrenderer/src/vrend/virgl_video_mf.c"

PREFIX="$SRC/prefix"
export PATH="$MSYS/ucrt64/bin:$MSYS/usr/bin:$PATH"
export PKG_CONFIG_PATH="$(cygpath -m "$PREFIX")/lib/pkgconfig"
W() { cygpath -m "$1"; }

# libepoxy: WGL only (no EGL or GLX on Windows).
meson setup --reconfigure "$(W "$SRC/build-epoxy")" "$(W "$SRC/libepoxy")" --prefix="$(W "$PREFIX")" \
  --buildtype=release -Degl=no -Dglx=no -Dx11=false -Dtests=false >/dev/null 2>&1 ||
  meson setup "$(W "$SRC/build-epoxy")" "$(W "$SRC/libepoxy")" --prefix="$(W "$PREFIX")" \
  --buildtype=release -Degl=no -Dglx=no -Dx11=false -Dtests=false
ninja -C "$(W "$SRC/build-epoxy")" install | tail -1

# virglrenderer: MSYS2's options (its defaults: on Windows no EGL/GLX
# platform; the worker makes WGL contexts and hands them in), and video
# (H.264 decoded by the GPU: gpu-worker/virgl_video_mf.c).
VOPTS=(--buildtype=release --wrap-mode=nodownload -Dvideo=true)
meson setup --reconfigure "$(W "$SRC/build-virgl")" "$(W "$SRC/virglrenderer")" --prefix="$(W "$PREFIX")" "${VOPTS[@]}" >/dev/null 2>&1 ||
  meson setup "$(W "$SRC/build-virgl")" "$(W "$SRC/virglrenderer")" --prefix="$(W "$PREFIX")" "${VOPTS[@]}"
ninja -C "$(W "$SRC/build-virgl")" install | tail -1

mkdir -p "$OUT"
cp "$PREFIX/bin/libvirglrenderer-1.dll" "$PREFIX/bin/libepoxy-0.dll" "$OUT/"
cp "$MSYS/ucrt64/bin/libgcc_s_seh-1.dll" "$MSYS/ucrt64/bin/libwinpthread-1.dll" "$OUT/"
echo "built virglrenderer $(git -C "$SRC/virglrenderer" describe --tags 2>/dev/null || echo "$VIRGL_REV") into $OUT"
