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
# virglrenderer: built from source (pinned, scripts/build-virgl.sh) when
# MSYS2's UCRT64 toolchain is there, else MSYS2's pinned binaries.
# BROMURE_VIRGL_BINARIES=1: the binaries anyway.
if [ ! -f "$PKG/.build/virgl/libvirglrenderer-1.dll" ] || [ ! -f "$PKG/.build/virgl/.from-source" -a -z "${BROMURE_VIRGL_BINARIES:-}" -a -x "${MSYS2_ROOT:-/c/msys64}/ucrt64/bin/meson.exe" ]; then
  if [ -z "${BROMURE_VIRGL_BINARIES:-}" ] && [ -x "${MSYS2_ROOT:-/c/msys64}/ucrt64/bin/meson.exe" ]; then
    bash "$PKG/scripts/build-virgl.sh" "$PKG/.build/virgl"
    touch "$PKG/.build/virgl/.from-source"
  else
    python "$PKG/scripts/fetch-virgl.py" "$(cygpath -w "$PKG/.build/virgl")"
  fi
fi
cp "$PKG/.build/virgl/"*.dll "$OUT/"
# ONNX Runtime for the camera's face swap (loaded at run time, beside the program).
python -I "$PKG/scripts/fetch-onnxruntime.py" "$(cygpath -w "$PKG/.build/onnxruntime")"
cp "$PKG/.build/onnxruntime/bin/"*.dll "$OUT/"
# WebView2's loader and the pages of the app's own windows (settings, launch picker).
python -I "$PKG/scripts/fetch-webview2.py" "$(cygpath -w "$PKG/.build/webview2")" >/dev/null
cp "$PKG/.build/webview2/bin/WebView2Loader.dll" "$OUT/"
# gvproxy: every VM's network (sessions, the image bake); found beside the program.
python -I "$PKG/scripts/fetch-gvproxy.py" "$(cygpath -w "$PKG/.build/gvproxy")" >/dev/null
cp "$PKG/.build/gvproxy/gvproxy.exe" "$OUT/"
rm -rf "$OUT/ui" && cp -r "$PKG/ui" "$OUT/ui"
OPT=/Od; [ "$CONFIG" = release ] && OPT=/O2
MSYS_NO_PATHCONV=1 clang-cl /nologo -fuse-ld=lld $OPT /Z7 /W3 -D_CRT_SECURE_NO_WARNINGS \
  -I "$(cygpath -w "$PKG/Sources/CVirtioGPUWire/include")" \
  "$(cygpath -w "$PKG/gpu-worker/main.c")" -o "$(cygpath -w "$OUT/bromure-gpu.exe")" \
  opengl32.lib d3d11.lib dxgi.lib dxguid.lib gdi32.lib user32.lib
echo "built $OUT/bromure-gpu.exe"
