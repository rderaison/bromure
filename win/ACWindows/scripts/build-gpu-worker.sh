#!/usr/bin/env bash
# Builds the browser's VirGL renderer worker (gpu-worker/main.c) into
# .build/<triple>/<config>/bromure-gpu.exe, beside bromure-browser.exe, and
# copies virglrenderer's DLLs there (scripts/fetch-virgl.py, cached in
# .build/virgl). Plain C: SwiftPM would link the Swift runtime into it.
#   win/ACWindows/scripts/build-gpu-worker.sh [debug|release]
set -euo pipefail
PKG="$(cd "$(dirname "$0")/.." && pwd)"
. "$PKG/scripts/env.sh"
CONFIG="${1:-debug}"
OUT="$PKG/.build/x86_64-unknown-windows-msvc/$CONFIG"
mkdir -p "$OUT" "$PKG/.build/virgl"
if [ ! -f "$PKG/.build/virgl/libvirglrenderer-1.dll" ]; then
  python "$PKG/scripts/fetch-virgl.py" "$(cygpath -w "$PKG/.build/virgl")"
fi
cp "$PKG/.build/virgl/"*.dll "$OUT/"
OPT=/Od; [ "$CONFIG" = release ] && OPT=/O2
MSYS_NO_PATHCONV=1 clang-cl /nologo -fuse-ld=lld $OPT /Z7 /W3 -D_CRT_SECURE_NO_WARNINGS \
  -I "$(cygpath -w "$PKG/Sources/CVirtioGPUWire/include")" \
  "$(cygpath -w "$PKG/gpu-worker/main.c")" -o "$(cygpath -w "$OUT/bromure-gpu.exe")" \
  opengl32.lib d3d11.lib dxgi.lib dxguid.lib gdi32.lib user32.lib
echo "built $OUT/bromure-gpu.exe"
