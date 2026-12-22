#!/bin/bash
# compile-assets.sh <app>/Contents <Icon Composer .icon> [catalog.xcassets]
# Compile a bundle's Assets.car: the macOS 26 icon (without it the .icns sits
# on a system plate; the .icns stays for anything that can't read a catalog)
# and, with a catalog, the app's accent colour. Needs Xcode 26+'s actool; an
# older one keeps the .icns and the system's accent. Used by build.sh and
# package.sh.
set -euo pipefail
CONTENTS="$1" COMPOSER="$2" CATALOG="${3:-}"
[ -n "$COMPOSER" ] && [ -d "$COMPOSER" ] || exit 0
NAME="$(basename "$COMPOSER" .icon)" PLIST="$CONTENTS/Info.plist"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
INPUTS=("$COMPOSER") ACCENT=()
if [ -n "$CATALOG" ]; then INPUTS+=("$CATALOG"); ACCENT=(--accent-color AccentColor); fi
if ! xcrun actool "${INPUTS[@]}" --compile "$TMP" \
        --platform macosx --target-device mac --minimum-deployment-target 14.0 \
        --app-icon "$NAME" ${ACCENT[@]+"${ACCENT[@]}"} --output-partial-info-plist "$TMP/partial.plist" \
        >"$TMP/log" 2>&1 || [ ! -f "$TMP/Assets.car" ]; then
    echo "warning: actool couldn't compile $COMPOSER; shipping the .icns only" >&2
    tail -5 "$TMP/log" >&2
    exit 0
fi
cp "$TMP/Assets.car" "$CONTENTS/Resources/Assets.car"
set_key() {
    /usr/libexec/PlistBuddy -c "Delete :$1" "$PLIST" 2>/dev/null || true
    /usr/libexec/PlistBuddy -c "Add :$1 string $2" "$PLIST"
}
set_key CFBundleIconName "$NAME"
if [ -n "$CATALOG" ]; then set_key NSAccentColorName AccentColor; fi
