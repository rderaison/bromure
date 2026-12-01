#!/usr/bin/env bash
# Builds the Windows server: links the shared sources, vendors the patched
# dependencies, then `swift build` with the right toolchain flags.
#   win/ACWindows/scripts/build.sh [-c release] [--target X] [...swift build args]
set -euo pipefail
PKG="$(cd "$(dirname "$0")/.." && pwd)"
. "$PKG/scripts/env.sh"
cd "$PKG"
python -I scripts/link-sources.py >/dev/null
python -I scripts/vendor-deps.py
swift package "${SWIFT_BUILD_FLAGS[@]:0:2}" resolve >/dev/null
for d in .build/checkouts/*/; do python -I scripts/materialize-symlinks.py "$d" >/dev/null; done
# No arguments: this package's products (a bare `swift build` would also
# build the dependencies' example programs, NIOSSL's among them, which don't
# build on Windows).
if [ $# -eq 0 ]; then
  for p in bromure-ac control-relay winposix-selftest; do
    swift build "${SWIFT_BUILD_FLAGS[@]}" --product "$p" || exit $?
  done
  exit 0
fi
exec swift build "${SWIFT_BUILD_FLAGS[@]}" "$@"
