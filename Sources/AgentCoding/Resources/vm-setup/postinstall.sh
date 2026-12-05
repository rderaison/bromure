#!/bin/sh
# Bromure Agentic Coding — base image postinstall script.
#
# Runs inside the same Alpine netboot installer environment as setup.sh,
# but against an ALREADY-INSTALLED Ubuntu disk (freshly downloaded from
# dl.bromure.io, or a local build being amended). It chroots into the
# image and executes the postinstall commands declared in img-catalog.json
# — this is where non-free software (Claude Code, Codex, Grok CLI, gcloud)
# lands on the end-user's machine, since the published image itself must
# stay free-software-only.
#
# The host watches stdout for SANDBOX_POSTINSTALL_DONE (success) or
# SANDBOX_POSTINSTALL_FAILED (any failure).
#
# Shares the host attaches:
#   setup        — this directory (read-only), same as setup.sh
#   postinstall  — a host temp dir containing steps/NNN-<slug>.sh, one file
#                  per accepted catalog step, executed in lexical order.
#                  Line 1 of each file is `# <human description>`.
#
# Pipeline:
#   1. Mount vda2 (root) + vda1 (ESP) and bind /dev /proc /sys.
#   2. Mount the postinstall share, copy the step files into the chroot.
#   3. chroot: proxy env up, run each step with retries, markers per step.
#   4. Restore resolv.conf, umount, sync, print marker.

set -e

# BROMURE_POSTINSTALL_LIVE=1: run from the installed system itself, booted
# (the Windows server, which has no installer VM): its root is mounted a
# second time at /mnt for the same chroot, the resolver is its own (/run
# bound in) and the final e2fsck is skipped (the file system is mounted).
# TARGET_DEV then names its disk (/dev/sda there).
LIVE=${BROMURE_POSTINSTALL_LIVE:-}
TARGET_DEV=${TARGET_DEV:-/dev/vda}
TARGET_EFI=${TARGET_DEV}1
TARGET_ROOT=${TARGET_DEV}2

log() { printf '[ac-postinstall] %s\n' "$*"; }
fail() { printf 'SANDBOX_POSTINSTALL_FAILED: %s\n' "$*"; exit 1; }

# Any other way out (a command failing under set -e) says so too: the host
# waits for one of the two markers, and without one it waits out its whole
# timeout (30 min) for a script that has already stopped.
trap 'rc=$?; [ "$rc" -eq 0 ] || printf "SANDBOX_POSTINSTALL_FAILED: postinstall.sh stopped (exit %s)\n" "$rc"' EXIT

# Processes a step left running in the chroot (an agent's daemon, gpg's
# agents) keep /mnt busy: stop them, named in the log, before unmounting.
stop_chroot_processes() {
    for sig in TERM KILL; do
        found=
        for p in /proc/[0-9]*; do
            root=$(readlink "$p/root" 2>/dev/null) || continue
            case "$root" in
                /mnt|/mnt/*)
                    found=1
                    [ "$sig" = TERM ] && log "stopping what a step left running: $(tr '\0' ' ' < "$p/cmdline" 2>/dev/null | cut -c1-120) (pid ${p#/proc/})"
                    kill -"$sig" "${p#/proc/}" 2>/dev/null || true ;;
            esac
        done
        [ -n "$found" ] || return 0
        sleep 2
    done
}

# umount, retried while the mount is still busy; a failure is reported.
umount_retry() {
    for i in 1 2 3 4 5; do
        umount "$1" 2>/dev/null && return 0
        sleep 2
    done
    umount "$1" || fail "can't unmount $1: still busy ($(fuser -m "$1" 2>/dev/null || echo 'no fuser'))"
}

# e2fsprogs for the final integrity check below — the published
# provisioner initramfs ships it, the netboot fallback doesn't.
# Best-effort: a transient apk failure skips the check (setup.sh's own
# e2fsck already gated the artifact we started from) rather than failing
# the whole postinstall.
command -v e2fsck >/dev/null 2>&1 \
    || ( apk update && apk add e2fsprogs ) >/dev/null 2>&1 || true

# ---------------------------------------------------------------------------
# Mount the installed system.
# ---------------------------------------------------------------------------

log "mounting installed system from $TARGET_ROOT"
# The netboot initramfs autoloads most fs modules on demand, but be
# explicit — unlike setup.sh we never ran mkfs here to warm them up.
modprobe ext4 2>/dev/null || true
modprobe vfat 2>/dev/null || true
mkdir -p /mnt
mount -t ext4 "$TARGET_ROOT" /mnt || fail "cannot mount root partition"
mount -t vfat "$TARGET_EFI" /mnt/boot/efi || fail "cannot mount EFI partition"

[ -d /dev/pts ] || mkdir /dev/pts
mountpoint -q /dev/pts || mount -t devpts devpts /dev/pts

mount --bind /dev      /mnt/dev
mount --bind /dev/pts  /mnt/dev/pts
mount -t proc  proc    /mnt/proc
mount -t sysfs sys     /mnt/sys

# ---------------------------------------------------------------------------
# Bring in the step files from the host.
# ---------------------------------------------------------------------------

log "mounting postinstall share"
mkdir -p /tmp/postinstall
mountpoint -q /tmp/postinstall || mount -t virtiofs postinstall /tmp/postinstall || fail "cannot mount postinstall share"

STEP_COUNT=$(ls /tmp/postinstall/steps/*.sh 2>/dev/null | wc -l | tr -d ' ')
log "found $STEP_COUNT postinstall step(s)"

rm -rf /mnt/tmp/bromure-postinstall
mkdir -p /mnt/tmp/bromure-postinstall
if [ "$STEP_COUNT" -gt 0 ]; then
    cp /tmp/postinstall/steps/*.sh /mnt/tmp/bromure-postinstall/
fi

# Same build-time var stash as setup.sh: the chroot reads the proxy base
# back without heredoc interpolation. ALPINE_REPO_BASE is the host's
# HTTP→HTTPS proxy when it's running — but when the proxy failed to
# start it's the plain Alpine CDN URL, which must NOT become the
# chroot's http_proxy (nothing proxies through a package mirror).
BROMURE_PROXY=""
if [ -n "${ALPINE_REPO_BASE:-}" ] && [ "$ALPINE_REPO_BASE" != "http://dl-cdn.alpinelinux.org" ]; then
    BROMURE_PROXY="$ALPINE_REPO_BASE"
fi
{
    echo "BROMURE_PROXY=$BROMURE_PROXY"
} > /mnt/tmp/bromure-build.env

# The installed image's /etc/resolv.conf is a symlink to systemd-resolved's
# stub — dangling inside a chroot (no /run tmpfs). Swap in the installer's
# resolv.conf for the duration and restore the symlink afterwards.
if [ -n "$LIVE" ]; then
    # /mnt/etc is the running system's /etc: its stub resolver, reachable
    # once /run is there too.
    mount --bind /run /mnt/run
else
    rm -f /mnt/etc/resolv.conf
    cp /etc/resolv.conf /mnt/etc/resolv.conf
fi

# ---------------------------------------------------------------------------
# Execute the steps inside the chroot.
# ---------------------------------------------------------------------------

log "entering ubuntu chroot"
chroot /mnt /bin/bash -e <<'CHROOT_EOF'
set -e
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a
export PATH=/usr/sbin:/usr/bin:/sbin:/bin:/usr/local/bin
export DEBIAN_PRIORITY=critical
. /tmp/bromure-build.env

# Some Macs refuse a guest's connection to the Mac itself (a VPN or
# security agent enforcing its tunnel, Local Network privacy) while the
# NAT out to the internet works — every step then dies on EHOSTUNREACH
# to the proxy. Check it answers; if it doesn't, go direct.
if [ -n "$BROMURE_PROXY" ]; then
    _hp="${BROMURE_PROXY##*://}"; _hp="${_hp%%/*}"
    _ok=""
    for _i in 1 2 3; do
        if timeout 5 bash -c ": >/dev/tcp/${_hp%%:*}/${_hp##*:}" 2>/dev/null; then _ok=1; break; fi
        sleep 2
    done
    if [ -z "$_ok" ]; then
        printf '[ac-postinstall-chroot] host proxy %s unreachable from the guest — fetching directly\n' "$_hp"
        ip -4 -o addr show 2>/dev/null | sed 's/^/[ac-postinstall-chroot]   /' || true
        ip -4 route 2>/dev/null | sed 's/^/[ac-postinstall-chroot]   /' || true
        BROMURE_PROXY=""
    fi
fi

# Route every request through the host's proxy — same rationale as the
# setup.sh bake: Apple's TLS handles VPN MITM setups that guest TLS
# stacks (Node, curl, apt-https) sometimes don't.
if [ -n "$BROMURE_PROXY" ]; then
    export http_proxy="$BROMURE_PROXY"
    export https_proxy="$BROMURE_PROXY"
    export HTTP_PROXY="$BROMURE_PROXY"
    export HTTPS_PROXY="$BROMURE_PROXY"
    _host_port="${BROMURE_PROXY##*://}"
    _proxy_host="${_host_port%%:*}"
    export no_proxy="localhost,127.0.0.1,::1,$_proxy_host"
    export NO_PROXY="$no_proxy"
    mkdir -p /etc/apt/apt.conf.d
    cat > /etc/apt/apt.conf.d/99-bromure-proxy <<APTCONF
Acquire::http::Proxy "$BROMURE_PROXY";
Acquire::https::Proxy "$BROMURE_PROXY";
Acquire::http::Proxy::$_proxy_host DIRECT;
Acquire::https::Proxy::$_proxy_host DIRECT;
APTCONF
fi

log() { printf '[ac-postinstall-chroot] %s (t+%ss)\n' "$*" "$SECONDS"; }

run_step() {
    # $1 = step script path. Line 1 is `# <description>`.
    local file="$1"
    local name
    name=$(sed -n '1s/^# *//p' "$file")
    [ -n "$name" ] || name=$(basename "$file")
    log "BEGIN step $name"
    local t0=$SECONDS
    local i
    # The user's customize script runs once: it's theirs, it may not be
    # safe to repeat, and a failure there is real, not a flaky mirror.
    local tries=3
    case "$file" in *-customize.sh) tries=1 ;; esac
    for i in $(seq 1 "$tries"); do
        if bash -e "$file"; then
            log "END   step $name (took $((SECONDS - t0))s)"
            return 0
        fi
        log "attempt $i/$tries failed: $name"
        if [ "$i" -lt "$tries" ]; then sleep 3; fi
    done
    printf 'SANDBOX_POSTINSTALL_FAILED: step failed after %s attempt(s): %s\n' "$tries" "$name"
    exit 1
}

for f in /tmp/bromure-postinstall/*.sh; do
    [ -e "$f" ] || continue
    run_step "$f"
done

# Leave no bake-time residue in the image.
rm -f /etc/apt/apt.conf.d/99-bromure-proxy
rm -rf /tmp/bromure-postinstall /tmp/bromure-build.env
apt-get clean 2>/dev/null || true

log "chroot phase complete"
CHROOT_EOF

# ---------------------------------------------------------------------------
# A workspace's first boot, prepared once for every workspace: the guest
# agent (from the setup share, the file the host stages at boot) writes its
# current unit, launcher, cached bytecode and /boot/efi nofail into the
# image, and sweeps Claude Code's nudge keys the steps above installed.
# Best effort: the agent does all of it at boot anyway, only later.
# ---------------------------------------------------------------------------
if [ -r /tmp/setup/bromure-agentd.py ]; then
    mkdir -p /mnt/tmp/bromure-prepare
    cp /tmp/setup/bromure-agentd.py /mnt/tmp/bromure-prepare/bromure-agentd.py
    log "preparing the first boot (agent unit, launcher, bytecode, nudge keys)"
    chroot /mnt /usr/bin/python3 -I /tmp/bromure-prepare/bromure-agentd.py --prepare-image \
        || log "first-boot preparation failed (non-fatal: the agent does it at boot)"
    rm -rf /mnt/tmp/bromure-prepare
fi

# ---------------------------------------------------------------------------
# Restore runtime resolv.conf and tear down.
# ---------------------------------------------------------------------------

rm -f /mnt/etc/resolv.conf
ln -sf /run/systemd/resolve/stub-resolv.conf /mnt/etc/resolv.conf

log "unmounting target"
stop_chroot_processes
umount /tmp/postinstall || true
umount /mnt/dev/pts || true
umount /mnt/dev     || true
umount /mnt/proc    || true
umount /mnt/sys     || true
[ -z "$LIVE" ] || umount /mnt/run || true
umount_retry /mnt/boot/efi
umount_retry /mnt
sync

# Same integrity gate as setup.sh: never promote an image whose
# superblock carries the ext4 error flag (it would force a repair on
# the user's next boot). -p auto-fixes + clears the flag; >= 4 is real
# uncorrected damage.
if [ -n "$LIVE" ]; then
    log "live run: no final e2fsck (the file system is mounted)"
elif command -v e2fsck >/dev/null 2>&1; then
    log "running final e2fsck on $TARGET_ROOT"
    e2fsck -f -p "$TARGET_ROOT" || {
        rc=$?
        if [ "$rc" -ge 4 ]; then
            fail "e2fsck found uncorrectable errors on $TARGET_ROOT (exit $rc)"
        fi
        log "e2fsck corrected issues (exit $rc)"
    }
else
    log "e2fsck unavailable — skipping final filesystem check"
fi

log "all done"
echo "SANDBOX_POSTINSTALL_DONE"
