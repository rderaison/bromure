#!/bin/bash
# embed-sidecar.sh — put Bromure Sidecar inside Bromure Agentic Coding as
# "This Mac" (Sources/AgentCoding/LocalMachine.swift): the app runs it as
# `Contents/Helpers/Bromure Sidecar.app/Contents/MacOS/bromure-sidecar
# __embedded <pid>` so agents can run on the Mac itself, beside the VMs.
#
# A trimmed copy of the standalone app: its binary, the tmux it runs agents
# in, its resource bundle (agent logos) — no URL scheme (the standalone app
# owns bromure-agent-host://), and no Sparkle of its own: the binary finds
# Bromure AC's Sparkle.framework and Swift back-deployment libraries through
# an rpath into the outer bundle's Frameworks.
#
# Usage: embed-sidecar.sh <ac-contents-dir> <build-dir> <sign-identity> [codesign args…]
# Expects `bromure-sidecar` (and its resource bundle) already built in
# <build-dir>. Run before signing the outer app (it signs the helper itself).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONTENTS="$1"; BUILD_DIR="$2"; SIGN_ID="$3"; shift 3
SIGN_ARGS=("$@")
SRC="$ROOT/Sources/AgentHost"
APP="$CONTENTS/Helpers/Bromure Sidecar.app"
BIN="$APP/Contents/MacOS/bromure-sidecar"

if [ ! -f "$BUILD_DIR/bromure-sidecar" ]; then
    echo "embed-sidecar: $BUILD_DIR/bromure-sidecar missing (build the bromure-sidecar product first)" >&2
    exit 1
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BUILD_DIR/bromure-sidecar" "$BIN"
cp "$SRC/Info.plist" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Delete :CFBundleURLTypes" "$APP/Contents/Info.plist" 2>/dev/null || true
if [ -d "$BUILD_DIR/bromure_bromure-sidecar.bundle" ]; then
    cp -R "$BUILD_DIR/bromure_bromure-sidecar.bundle" "$APP/Contents/Resources/"
fi

# Contents/Helpers/Bromure Sidecar.app/Contents/MacOS → the outer Contents/Frameworks.
install_name_tool -add_rpath "@executable_path/../../../../Frameworks" "$BIN" 2>/dev/null || true
"$ROOT/scripts/embed-swift-backdeploy.sh" "$BIN" "$CONTENTS/Frameworks" "$SIGN_ID" ${SIGN_ARGS[@]+"${SIGN_ARGS[@]}"}

if [ ! -x "$ROOT/vendor/tmux/bin/tmux" ]; then
    echo "vendor/tmux missing — running tools/build-tmux.sh…"
    "$ROOT/tools/build-tmux.sh"
fi
cp "$ROOT/vendor/tmux/bin/tmux" "$APP/Contents/MacOS/tmux"
codesign --force --sign "$SIGN_ID" --options runtime ${SIGN_ARGS[@]+"${SIGN_ARGS[@]}"} "$APP/Contents/MacOS/tmux"
codesign --force --sign "$SIGN_ID" --options runtime ${SIGN_ARGS[@]+"${SIGN_ARGS[@]}"} \
    --entitlements "$SRC/AgentHost.entitlements" "$APP"
echo "Embedded Bromure Sidecar (This Mac) with tmux $(cat "$ROOT/vendor/tmux/VERSION" 2>/dev/null)."
