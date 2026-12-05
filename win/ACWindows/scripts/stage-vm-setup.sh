#!/usr/bin/env bash
# Stages the guest scripts and the app's resources (agentd and what the daemon stages beside it) where
# the Windows daemon looks for them: %LOCALAPPDATA%\bromure-ac\share\bromure-ac\vm-setup
# (DaemonConfig's agentdPath; BROMURE_AGENTD overrides). The vm-setup step of
# linux/install-user-service.sh: only what git tracks, built in vm-setup.new
# and swapped in whole.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
DATA="$(cygpath -u "${XDG_DATA_HOME:-$LOCALAPPDATA/bromure-ac/share}")"
VS="$DATA/bromure-ac/vm-setup"
rm -rf -- "$VS.new" "$VS.old"
mkdir -p "$VS.new"
git -C "$ROOT" ls-files -z Sources/AgentCoding/Resources/vm-setup \
  | tar -C "$ROOT" --null -T - -cf - | tar -C "$VS.new" --strip-components=4 --no-same-owner -xf -
for f in bromure-agentd.py bromure-attestd.py bromure-strict.py bromure-sandboxd sentry-dist/src/bromure_sentry.c; do
  [ -e "$VS.new/$f" ] || { echo "$(basename "$0"): the guest scripts didn't copy ($f)" >&2; exit 1; }
done
[ -d "$VS" ] && mv "$VS" "$VS.old"
mv "$VS.new" "$VS"
rm -rf -- "$VS.old"
echo "staged $VS ($(find "$VS" -type f | wc -l) files)"
# The app's resources (catalog.json, img-catalog.json, vm-setup/, ...), where
# the daemon looks for them (ResourceBundle.swift: <data>/bromure-ac/resources).
RS="$DATA/bromure-ac/resources"
rm -rf -- "$RS.new"
mkdir -p "$RS.new"
git -C "$ROOT" ls-files -z Sources/AgentCoding/Resources   | tar -C "$ROOT" --null -T - -cf - | tar -C "$RS.new" --strip-components=3 --no-same-owner -xf -
[ -e "$RS.new/catalog.json" ] || { echo "$(basename "$0"): the resources didn't copy (catalog.json)" >&2; exit 1; }
rm -rf -- "$RS"
mv "$RS.new" "$RS"
echo "staged $RS ($(find "$RS" -type f | wc -l) files)"
