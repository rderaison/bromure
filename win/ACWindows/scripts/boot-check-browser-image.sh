#!/usr/bin/env bash
# A cheap boot check of a baked Windows browser image on a Linux KVM host
# (Jenkinsfile.browser-image-amd64): QEMU boots the image's own vmlinuz and
# initrd.img with the session's command line (bromure-browser's
# BrowserSession), its base.vhdx read through a throwaway snapshot (the disk
# is never written), no network, until systemd reaches multi-user (or a
# login prompt). It shows the kernel, the initrd and the VHDX fit together
# and the root file system mounts by its label. It is not Windows' session
# check (Hyper-V's SCSI disk, the agents, Chromium, the GPU): that is
# verify-browser-image.sh's, on a Windows agent.
#
#   win/ACWindows/scripts/boot-check-browser-image.sh <image dir> <log> [timeout s]
#
# Exit 0: PASS. Anything else: FAIL (the console is in <log>).
set -euo pipefail

img="${1:?usage: boot-check-browser-image.sh <image dir> <log> [timeout s]}"
log="${2:?usage: boot-check-browser-image.sh <image dir> <log> [timeout s]}"
timeout_s="${3:-300}"
QEMU="${QEMU:-qemu-system-x86_64}"

for f in base.vhdx vmlinuz initrd.img; do
    [ -s "$img/$f" ] || { echo "FAIL: $img has no $f"; exit 1; }
done
command -v "$QEMU" >/dev/null || { echo "FAIL: no $QEMU (apt install qemu-system-x86)"; exit 1; }
[ -r /dev/kvm ] && [ -w /dev/kvm ] || { echo "FAIL: /dev/kvm isn't read-write for $(id -un)"; exit 1; }

: > "$log"
pid=""
cleanup() {
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
        kill "$pid" 2>/dev/null || true
        for _ in 1 2 3 4 5; do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
        kill -9 "$pid" 2>/dev/null || true
    fi
}
trap cleanup EXIT

# snapshot=on: writes go to a temporary file QEMU deletes; base.vhdx is
# opened read-only.
"$QEMU" -enable-kvm -cpu host -smp 2 -m 2048 -nographic -no-reboot \
    -nic none -serial "file:$log" -monitor none \
    -kernel "$img/vmlinuz" -initrd "$img/initrd.img" \
    -append "console=ttyS0 root=LABEL=root rootfstype=ext4 rw net.ifnames=0 systemd.show_status=1 panic=-1" \
    -drive "file=$img/base.vhdx,format=vhdx,if=virtio,snapshot=on" \
    </dev/null >/dev/null 2>&1 &
pid=$!

deadline=$(( $(date +%s) + timeout_s ))
while :; do
    if grep -qE 'Reached target .*(Multi-User|multi-user|Graphical|graphical)| login: ' "$log"; then
        echo "PASS: the image booted to $(grep -oE 'Reached target .*(Multi-User|multi-user|Graphical|graphical)[^\r]*| login: ' "$log" | tail -1)"
        grep -m1 -E 'Linux version' "$log" | tr -d '\r' || true
        exit 0
    fi
    if grep -qE 'Kernel panic|emergency mode|Give root password|Cannot open root device|VFS: Unable to mount root' "$log"; then
        echo "FAIL: the boot failed:"
        grep -E 'Kernel panic|emergency mode|Give root password|Cannot open root device|VFS: Unable to mount root' "$log" | tr -d '\r' | head -5
        exit 1
    fi
    if ! kill -0 "$pid" 2>/dev/null; then
        echo "FAIL: QEMU exited before the boot finished (console: $log)"
        tail -20 "$log" | tr -d '\r'
        exit 1
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
        echo "FAIL: no multi-user target or login prompt in ${timeout_s} s (console: $log)"
        tail -20 "$log" | tr -d '\r'
        exit 1
    fi
    sleep 2
done
