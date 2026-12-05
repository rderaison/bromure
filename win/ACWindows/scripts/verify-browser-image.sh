#!/usr/bin/env bash
# Boots a baked Windows browser image in a real session and checks it works
# before it's published (Jenkinsfile.browser-image-amd64): the guest's agents
# connect, Chromium opens the start page over the network, and the image's
# graphics, sound and camera devices are there.
#
#   win/ACWindows/scripts/verify-browser-image.sh <bromure-browser.exe> <image dir> [log]
#
# The session is a window: run on an interactive desktop (the Jenkins agent
# logged on, not a service in session 0). gvproxy: beside the program (the
# build fetches it), or BROMURE_PASST.
# Exit 0 when every check passes, 1 with the failed checks listed.
set -euo pipefail

exe="${1:?usage: verify-browser-image.sh <bromure-browser.exe> <image dir> [log]}"
img="${2:?usage: verify-browser-image.sh <bromure-browser.exe> <image dir> [log]}"
log="${3:-$(mktemp -t verify-browser-image.XXXXXX.log)}"
for f in base.vhdx vmlinuz initrd.img image-version; do
    [ -s "$img/$f" ] || { echo "verify: $img/$f is missing"; exit 1; }
done

# The guest checks run through the debug shell agent once the desktop is up
# (--type-after 25: about 30 s into the session). Each prints a marker line.
checks='
curl -s --max-time 5 http://127.0.0.1:9222/json/list | grep -q "\"title\": \"Example Domain\"" && echo "CHECK page OK" || echo "CHECK page FAIL"
pgrep -x chromium >/dev/null || pgrep -f "chromium.*--remote-debugging" >/dev/null && echo "CHECK chromium OK" || echo "CHECK chromium FAIL"
[ -e /dev/dri/renderD128 ] && echo "CHECK gpu OK" || echo "CHECK gpu FAIL"
grep -q virtio /proc/asound/cards 2>/dev/null && echo "CHECK sound OK" || echo "CHECK sound FAIL"
ls /dev/video* >/dev/null 2>&1 && echo "CHECK camera OK" || echo "CHECK camera FAIL"
'

echo "verify: booting $img (log: $log)"
BROMURE_DEBUG_CLAUDE=1 "$exe" run \
    --image "$(cygpath -w "$img")" \
    --url https://example.com/ \
    --webcam --microphone \
    --seconds 50 --type-after 25 \
    --guest-cmd "$checks" > "$log" 2>&1 || true

fail=()
grep -q "tabs: the guest's tab agent connected" "$log" || fail+=("tab agent")
grep -q "keyboard agent connected" "$log" || fail+=("input agents")
for c in page chromium gpu sound camera; do
    grep -qx "CHECK $c OK" "$log" || fail+=("$c")  # whole lines: the log echoes the commands
done

if [ ${#fail[@]} -eq 0 ]; then
    echo "verify: the image works (agents, page, Chromium, GPU, sound, camera)"
    exit 0
fi
echo "verify: FAILED: ${fail[*]}"
echo "--- session log (last 60 lines) ---"
tail -60 "$log"
exit 1
