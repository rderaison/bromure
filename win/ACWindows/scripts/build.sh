#!/usr/bin/env bash
# Builds the Windows server: links the shared sources, vendors the patched
# dependencies, then `swift build` with the right toolchain flags.
#   win/ACWindows/scripts/build.sh [-c release] [--target X] [...swift build args]
set -euo pipefail
PKG="$(cd "$(dirname "$0")/.." && pwd)"
. "$PKG/scripts/env.sh"
cd "$PKG"
# Quiet steps: their output only when they fail (some tools, swift
# among them, report errors on standard output).
quiet() { local out; out=$("$@" 2>&1) || { local rc=$?; echo "$out"; echo "failed ($rc): $*" >&2; exit $rc; }; }
quiet python -I scripts/link-sources.py
python -I scripts/vendor-deps.py
# WebView2's SDK (the app's own windows; CWebView builds against its header).
quiet python -I scripts/fetch-webview2.py "$(cygpath -w "$PKG/.build/webview2")"
quiet swift package "${SWIFT_BUILD_FLAGS[@]:0:2}" ${SWIFT_MANIFEST_FLAGS[@]+"${SWIFT_MANIFEST_FLAGS[@]}"} resolve
for d in .build/checkouts/*/; do quiet python -I scripts/materialize-symlinks.py "$d"; done
# No arguments: this package's products (a bare `swift build` would also
# build the dependencies' example programs, NIOSSL's among them, which don't
# build on Windows).
if [ $# -eq 0 ]; then
  for p in bromure-ac control-relay winposix-selftest bromure-browser; do
    swift build "${SWIFT_BUILD_FLAGS[@]}" --product "$p" || exit $?
  done
  exec bash "$PKG/scripts/build-gpu-worker.sh" debug
fi
swift build "${SWIFT_BUILD_FLAGS[@]}" "$@" || exit $?
# The browser's renderer worker goes beside it (plain C, not SwiftPM's).
case " $* " in
  *" bromure-browser "*)
    config=debug
    case " $* " in *" -c release "*|*" --configuration release "*) config=release ;; esac
    exec bash "$PKG/scripts/build-gpu-worker.sh" "$config" ;;
esac
