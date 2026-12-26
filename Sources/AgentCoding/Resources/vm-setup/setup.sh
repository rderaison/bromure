#!/bin/sh
# Bromure Agentic Coding — base image build script (free software only).
#
# Runs inside an Alpine Linux netboot installer driven by the host over
# the serial console. The host watches stdout for the SANDBOX_SETUP_DONE
# marker (success) or SANDBOX_SETUP_FAILED (any failure).
#
# The image this script produces is redistributable: everything installed
# here carries a free-software license (MIT/Apache/GPL/OFL). Non-free
# software (Claude Code, Codex, Grok CLI, gcloud) is installed later, on
# the end-user's machine, by the img-catalog.json postinstall steps —
# see postinstall.sh in this directory. This is what lets Jenkins publish
# the built image to dl.bromure.io for download.
#
# Pipeline:
#   1. Partition vda (GPT, EFI + ext4) and format.
#   2. debootstrap Ubuntu 24.04 (Noble) for the installer's arch (arm64
#      on Apple Silicon, amd64 on Linux/KVM hosts) onto /mnt.
#   3. Bind-mount /dev /proc /sys, chroot, install kernel/grub/tooling.
#   4. grub-install for EFI boot from vda1.
#   5. umount, sync, print marker.
#
# This script trusts the host network filter to gate egress; it does not
# add its own DNS entries. If apk/apt fail, that's an upstream config issue.

set -e

# Args from the host: $1 = host backingScaleFactor (1 on regular display,
# 2 on Retina). Used in the chroot to compute the kitty font size.
DISPLAY_SCALE="${1:-2}"

UBUNTU_RELEASE="${UBUNTU_RELEASE:-noble}"
TARGET_DEV=/dev/vda
TARGET_EFI=${TARGET_DEV}1
TARGET_ROOT=${TARGET_DEV}2

log() { printf '[ac-setup] %s\n' "$*"; }
fail() { printf 'SANDBOX_SETUP_FAILED: %s\n' "$*"; exit 1; }

# The image is built for the installer's own arch. The Mac bakes arm64
# under VZ (console hvc0); a Linux host bakes amd64 under QEMU/KVM, where
# the console is the 8250 UART ttyS0. GUEST_CONSOLE overrides the console.
case "$(uname -m)" in
    aarch64)
        DEB_ARCH=arm64; GRUB_TARGET=arm64-efi; EFI_BOOT_ID=BOOTAA64
        GUEST_CONSOLE="${GUEST_CONSOLE:-hvc0}"
        # arm64.nosme: disable ARM Scalable Matrix Extension. Same option the
        # browser sets — Apple Silicon doesn't expose SME and some kernel
        # configs break early-boot when probing it.
        ARCH_KERNEL_ARGS="arm64.nosme"
        UBUNTU_MIRROR="${UBUNTU_MIRROR:-http://ports.ubuntu.com/ubuntu-ports}" ;;
    x86_64)
        DEB_ARCH=amd64; GRUB_TARGET=x86_64-efi; EFI_BOOT_ID=BOOTX64
        GUEST_CONSOLE="${GUEST_CONSOLE:-ttyS0}"
        # ia32_emulation=0: no 32-bit syscall entry (int 0x80, compat
        # binaries). The kernel sentry probes the 64-bit wrappers
        # (__x64_sys_*), not __ia32_sys_*, so this closes the entry it
        # doesn't watch; nothing in the image is 32-bit.
        ARCH_KERNEL_ARGS="ia32_emulation=0"
        UBUNTU_MIRROR="${UBUNTU_MIRROR:-http://archive.ubuntu.com/ubuntu}" ;;
    *) fail "unsupported installer arch $(uname -m)" ;;
esac

retry() {
    for i in 1 2 3; do
        "$@" && return 0
        log "retry $i/3 failed: $*"
        sleep 2
    done
    fail "command failed after 3 attempts: $*"
}

# ---------------------------------------------------------------------------
# Alpine-side: install the bootstrap toolchain.
# debootstrap is in the community repo; ensure it's enabled.
# ---------------------------------------------------------------------------

log "preparing alpine bootstrap toolchain"
. /etc/os-release 2>/dev/null || true
ALPINE_VER="${VERSION_ID:-3.22}"
ALPINE_VER_SHORT=$(echo "$ALPINE_VER" | cut -d. -f1,2)
# Community repo URL must match the main repo's host — the host runs
# an HTTP→HTTPS proxy (AlpinePackageProxy) and exports its base URL
# via ALPINE_REPO_BASE so apk's repo and our community line both go
# through the same channel. If the proxy isn't running (env unset)
# fall back to plain HTTP at the CDN. Either way, apk verifies every
# package's RSA signature against keys in alpine-keys, so HTTP-vs-
# HTTPS only affects transport — not integrity.
: "${ALPINE_REPO_BASE:=http://dl-cdn.alpinelinux.org}"
if ! grep -q '/community' /etc/apk/repositories; then
    echo "${ALPINE_REPO_BASE}/alpine/v${ALPINE_VER_SHORT}/community" \
        >> /etc/apk/repositories
fi

# Route every outer-shell HTTP(S) call (debootstrap → wget, the
# nlplug-related curl invocations, etc.) through the same host proxy.
# Without this, debootstrap fetches Ubuntu packages from
# ports.ubuntu.com directly and we lose proxy visibility + uniform
# VPN handling for that ~150 MB chunk of the bake.
#
# The proxy host MUST be in no_proxy. apk's repo URL also points at
# the proxy (192.168.64.1:PORT/alpine/...); if HTTP_PROXY routes
# *that* through itself, apk sends an absolute-URL request and we
# loop forever (forward-proxy code promotes to HTTPS and dials
# 192.168.64.1:PORT/... which we don't speak TLS for).
if [ -n "$ALPINE_REPO_BASE" ] && [ "$ALPINE_REPO_BASE" != "http://dl-cdn.alpinelinux.org" ]; then
    export http_proxy="$ALPINE_REPO_BASE"
    export https_proxy="$ALPINE_REPO_BASE"
    export HTTP_PROXY="$ALPINE_REPO_BASE"
    export HTTPS_PROXY="$ALPINE_REPO_BASE"
    # Extract host from http://host:port — strip scheme, then port.
    _host_port="${ALPINE_REPO_BASE##*://}"
    _proxy_host="${_host_port%%:*}"
    export no_proxy="localhost,127.0.0.1,::1,$_proxy_host"
    export NO_PROXY="$no_proxy"
fi

retry apk update
# GNU tar + xz + zstd: debootstrap's dpkg-deb extractor shells out to tar,
# and BusyBox tar fails on some Ubuntu .deb data tarballs (xattrs, etc.).
# zstd is needed because newer Ubuntu compresses control.tar.zst.
retry apk add e2fsprogs dosfstools parted util-linux \
    ca-certificates wget debootstrap \
    tar xz zstd

# ---------------------------------------------------------------------------
# Partition + format target disk.
#  - 512 MiB FAT32 EFI System Partition
#  - rest ext4 root
# ---------------------------------------------------------------------------

log "partitioning $TARGET_DEV"
# parted is in the base toolchain we just installed; sgdisk would be
# preferable but Alpine doesn't ship it under a stable package name.
parted -s "$TARGET_DEV" \
    mklabel gpt \
    mkpart EFI  fat32 1MiB 513MiB \
    mkpart root ext4  513MiB 100% \
    set 1 esp on
partprobe "$TARGET_DEV" 2>/dev/null || true

# Wait for the kernel to expose the new partitions; busybox mdev is
# slower than udev and partprobe alone may race the next mkfs.
for i in 1 2 3 4 5; do
    [ -b "$TARGET_EFI" ] && [ -b "$TARGET_ROOT" ] && break
    sleep 1
done

mkfs.vfat -F32 -n EFI "$TARGET_EFI"
mkfs.ext4 -q -F -L root "$TARGET_ROOT"

mkdir -p /mnt
mount -t ext4 "$TARGET_ROOT" /mnt
mkdir -p /mnt/boot/efi
mount -t vfat "$TARGET_EFI" /mnt/boot/efi

# ---------------------------------------------------------------------------
# debootstrap Ubuntu Noble.
# --variant=minbase keeps the rootfs small; everything we need lands in
# the chroot phase below.
# ---------------------------------------------------------------------------

log "debootstrapping Ubuntu $UBUNTU_RELEASE (this is the slow step, ~3-5 min)"
retry debootstrap \
    --arch="$DEB_ARCH" \
    --variant=minbase \
    --include=ca-certificates,curl,gnupg,sudo,locales,tzdata \
    --components=main,universe \
    "$UBUNTU_RELEASE" /mnt "$UBUNTU_MIRROR"

# ---------------------------------------------------------------------------
# Set up sources.list inside the chroot so apt finds main + universe.
# ---------------------------------------------------------------------------

cat > /mnt/etc/apt/sources.list <<EOF
deb $UBUNTU_MIRROR $UBUNTU_RELEASE main universe
deb $UBUNTU_MIRROR ${UBUNTU_RELEASE}-updates main universe
deb $UBUNTU_MIRROR ${UBUNTU_RELEASE}-security main universe
EOF

# fstab — reference partitions by label so device renames don't break boot.
# Virtiofs entries use `nofail` so that when the host doesn't attach the
# share (e.g. profile without a project folder) boot still completes.
cat > /mnt/etc/fstab <<'EOF'
LABEL=root     /               ext4     defaults,noatime  0  1
LABEL=EFI      /boot/efi       vfat     umask=0077,nofail,x-systemd.automount 0  2
bromure-home   /home/ubuntu            virtiofs  nofail,defaults     0  0
bromure-meta   /mnt/bromure-meta       virtiofs  nofail,ro,defaults  0  0
bromure-outbox /mnt/bromure-outbox     virtiofs  nofail,defaults     0  0
share-1        /mnt/bromure-share-1    virtiofs  nofail,defaults     0  0
share-2        /mnt/bromure-share-2    virtiofs  nofail,defaults     0  0
share-3        /mnt/bromure-share-3    virtiofs  nofail,defaults     0  0
share-4        /mnt/bromure-share-4    virtiofs  nofail,defaults     0  0
share-5        /mnt/bromure-share-5    virtiofs  nofail,defaults     0  0
share-6        /mnt/bromure-share-6    virtiofs  nofail,defaults     0  0
share-7        /mnt/bromure-share-7    virtiofs  nofail,defaults     0  0
share-8        /mnt/bromure-share-8    virtiofs  nofail,defaults     0  0
EOF
# Pre-create mount points. /home/ubuntu is handled by useradd below.
# share-{1..8} are pre-allocated slots — each profile-folder picks one.
mkdir -p /mnt/mnt/bromure-meta /mnt/mnt/bromure-outbox \
         /mnt/mnt/bromure-share-1 /mnt/mnt/bromure-share-2 \
         /mnt/mnt/bromure-share-3 /mnt/mnt/bromure-share-4 \
         /mnt/mnt/bromure-share-5 /mnt/mnt/bromure-share-6 \
         /mnt/mnt/bromure-share-7 /mnt/mnt/bromure-share-8

# Skip the optional virtiofs slots the host didn't attach (it lists the tags
# it attached under /mnt/bromure-meta/virtiofs-tags/) instead of logging a red
# "FAILED to mount" for each absent one on every boot. Same text as agentd's
# task_mount_conditions, which also installs these on older images at runtime.
# The `|!…/virtiofs-tags` alternative keeps mounting when the marker dir is
# absent (a host that doesn't write markers).
for slot in "bromure-home:home-ubuntu.mount" \
            share-1:'mnt-bromure\x2dshare\x2d1.mount' share-2:'mnt-bromure\x2dshare\x2d2.mount' \
            share-3:'mnt-bromure\x2dshare\x2d3.mount' share-4:'mnt-bromure\x2dshare\x2d4.mount' \
            share-5:'mnt-bromure\x2dshare\x2d5.mount' share-6:'mnt-bromure\x2dshare\x2d6.mount' \
            share-7:'mnt-bromure\x2dshare\x2d7.mount' share-8:'mnt-bromure\x2dshare\x2d8.mount'; do
    tag="${slot%%:*}"; unit="${slot#*:}"
    mkdir -p "/mnt/etc/systemd/system/${unit}.d"
    cat > "/mnt/etc/systemd/system/${unit}.d/bromure-attached.conf" <<DROPIN
# Bromure AC: managed by bromure-agentd (skip the mount when the
# host didn't attach this virtiofs tag).
[Unit]
RequiresMountsFor=/mnt/bromure-meta
ConditionPathExists=|/mnt/bromure-meta/virtiofs-tags/${tag}
ConditionPathExists=|!/mnt/bromure-meta/virtiofs-tags
DROPIN
done

# Hostname + hosts. Write the full /etc/hosts so loopback resolution works
# even when debootstrap leaves the file empty/missing.
echo "bromure-ac" > /mnt/etc/hostname
cat > /mnt/etc/hosts <<'EOH'
127.0.0.1       localhost
127.0.1.1       bromure-ac
::1             ip6-localhost ip6-loopback
ff02::1         ip6-allnodes
ff02::2         ip6-allrouters
EOH

# No IPv6 in the guest: the host's v4-only NAT/filter path can't route a
# v6 address, and a LAN that advertises v6 without working egress makes
# every AAAA connect blackhole. With v6 off, `localhost` must resolve to
# 127.0.0.1 only (tools that try ::1 first would stall on a dead address).
mkdir -p /mnt/etc/sysctl.d
cat > /mnt/etc/sysctl.d/99-bromure-noipv6.conf <<'EOSYSCTL'
net.ipv6.conf.all.disable_ipv6=1
net.ipv6.conf.default.disable_ipv6=1
EOSYSCTL

# Stash build-time vars so the chroot can read them back without us
# having to interpolate through a quoted heredoc. ALPINE_REPO_BASE is
# also our HTTP→HTTPS proxy base; the chroot uses it as http(s)_proxy
# so npm / curl / apt route through the host's URLSession upstream,
# bypassing whatever VPN-side TLS quirk breaks guest libraries.
mkdir -p /mnt/tmp
{
    echo "DISPLAY_SCALE=$DISPLAY_SCALE"
    echo "BROMURE_PROXY=$ALPINE_REPO_BASE"
    echo "DEB_ARCH=$DEB_ARCH"
    echo "GRUB_TARGET=$GRUB_TARGET"
    echo "EFI_BOOT_ID=$EFI_BOOT_ID"
    echo "GUEST_CONSOLE=$GUEST_CONSOLE"
    echo "ARCH_KERNEL_ARGS=\"$ARCH_KERNEL_ARGS\""
} > /mnt/tmp/bromure-build.env

# Resolv: cloud-init isn't running here; copy the installer's resolv.conf.
# Runtime systemd-resolved will replace this on first boot.
cp /etc/resolv.conf /mnt/etc/resolv.conf

# ---------------------------------------------------------------------------
# Bind-mount + enter chroot for the rest of provisioning.
# Phase-2 logic lives in this heredoc. setup.sh stays a single file so the
# host only has to share one script via virtiofs.
# ---------------------------------------------------------------------------

# Alpine's installer environment doesn't always have devpts mounted
# at /dev/pts (the directory may not even exist on /dev which is a
# bare devtmpfs from our rdinit shim). Without /dev/pts on the host,
# `mount --bind /dev /mnt/dev` brings a /dev view that lacks a pts
# directory and the follow-up `mount --bind /dev/pts /mnt/dev/pts`
# fails with "mount point does not exist". Materialise it first.
[ -d /dev/pts ] || mkdir /dev/pts
mountpoint -q /dev/pts || mount -t devpts devpts /dev/pts

mount --bind /dev      /mnt/dev
mount --bind /dev/pts  /mnt/dev/pts
mount -t proc  proc    /mnt/proc
mount -t sysfs sys     /mnt/sys

log "entering ubuntu chroot"
chroot /mnt /bin/bash -e <<'CHROOT_EOF'
set -e
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
# Disable apt's pseudo-graphical progress so we don't get stuck looking at
# a redrawn line that doesn't show forward motion.
export DEBIAN_PRIORITY=critical
# Bring in build-time vars (DISPLAY_SCALE etc.) stashed by outer setup.sh.
. /tmp/bromure-build.env
KITTY_FONT_SIZE=$((14 * DISPLAY_SCALE))

# Route every guest HTTP(S) request through the host's proxy. The
# host's URLSession (Apple's TLS) handles VPN MITM cleanly where
# guest TLS stacks (Node, apt-https, curl) sometimes hang.
#
# All of it goes through — Ubuntu mirrors included. The proxy's
# forward-proxy mode promotes upstream HTTP requests to HTTPS via
# URLSession, and Canonical's mirrors support HTTPS, so this works
# uniformly. The benefit is one source of truth for every package
# the bake fetches (logged via the proxy's recordHost / stop()
# summary) and a single network-handling code path. The cost is
# proxy overhead on .deb downloads, which is acceptable for a
# one-time bake.
if [ -n "$BROMURE_PROXY" ]; then
    export http_proxy="$BROMURE_PROXY"
    export https_proxy="$BROMURE_PROXY"
    export HTTP_PROXY="$BROMURE_PROXY"
    export HTTPS_PROXY="$BROMURE_PROXY"
    # Loopback + proxy host bypass. The proxy host MUST be here, or
    # tools whose URL points at the proxy itself try to route the
    # request *through* the proxy, the proxy promotes it to HTTPS
    # against itself, and we hang. apk's repo URL is exactly this.
    _host_port="${BROMURE_PROXY##*://}"
    _proxy_host="${_host_port%%:*}"
    export no_proxy="localhost,127.0.0.1,::1,$_proxy_host"
    export NO_PROXY="$no_proxy"
    # apt's libapt also reads this config file (env vars usually
    # work in current apt but the explicit config is defensive +
    # gives a visible record of the override).
    mkdir -p /etc/apt/apt.conf.d
    cat > /etc/apt/apt.conf.d/99-bromure-proxy <<APTCONF
Acquire::http::Proxy "$BROMURE_PROXY";
Acquire::https::Proxy "$BROMURE_PROXY";
Acquire::http::Proxy::$_proxy_host DIRECT;
Acquire::https::Proxy::$_proxy_host DIRECT;
APTCONF
fi

# apt over IPv4 only, in the shipped image too: a LAN can hand the VM a
# v6 address and route with no v6 egress behind them, and apt then sits
# on a mirror's AAAA record until it times out, fetch after fetch.
mkdir -p /etc/apt/apt.conf.d
echo 'Acquire::ForceIPv4 "true";' > /etc/apt/apt.conf.d/99force-ipv4

log() { printf '[ac-chroot] %s (t+%ss)\n' "$*" "$SECONDS"; }
fail() { printf 'SANDBOX_SETUP_FAILED: %s\n' "$*"; exit 1; }

# Wrap a command with begin/end markers + duration so silent steps can be
# distinguished from genuinely hung ones in the host's serial tail.
step() {
    local name="$1"; shift
    log "BEGIN $name"
    local t0=$SECONDS
    "$@"
    log "END   $name (${SECONDS}s, took $((SECONDS - t0))s)"
}

retry() {
    for i in 1 2 3; do
        "$@" && return 0
        log "retry $i/3 failed: $*"
        sleep 3
    done
    fail "command failed after 3 attempts: $*"
}

# Locale.
sed -i 's/^# *en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
locale-gen
update-locale LANG=en_US.UTF-8

# ---------------------------------------------------------------------------
# Kernel + EFI bootloader.
# ---------------------------------------------------------------------------

step "apt-get update" \
    retry apt-get update -y -qq
# Pull every security + bug-fix update that landed since the base
# noble release. Without this, `apt upgrade` on first launch in the
# user's VM would surface a wall of pending updates immediately —
# we'd rather ship a base image that's already current.
step "apt-get dist-upgrade (catch security + bug fixes)" \
    retry apt-get dist-upgrade -y -q -o Dpkg::Options::="--force-confnew"
step "apt-get install kernel+grub+systemd+base" \
    retry apt-get install -y -q --no-install-recommends \
        linux-image-virtual initramfs-tools \
        "grub-efi-$DEB_ARCH" "grub-efi-$DEB_ARCH-bin" efibootmgr \
        systemd systemd-sysv systemd-resolved udev \
        iproute2 iputils-ping netbase isc-dhcp-client \
        openssh-client git build-essential pkg-config \
        less nano vim screen tmux \
        docker.io \
        fontconfig

# Boot straight into the default kernel — no menu, no timeout. Hides
# the GRUB prompt entirely unless the user holds Shift at boot.
# The serial console only (`console=hvc0` on VZ, ttyS0 on QEMU; no tty1)
# so the kernel doesn't paint boot logs onto the framebuffer the user
# sees — they go to the host serial instead.
# `loglevel=0` + `vt.global_cursor_default=0` further suppresses any
# residual console output before X starts.
cat > /etc/default/grub <<EOF
GRUB_DEFAULT=0
GRUB_TIMEOUT=0
GRUB_TIMEOUT_STYLE=hidden
GRUB_RECORDFAIL_TIMEOUT=0
GRUB_DISTRIBUTOR=Ubuntu
GRUB_CMDLINE_LINUX_DEFAULT="quiet loglevel=0 vt.global_cursor_default=0"
GRUB_CMDLINE_LINUX="console=$GUEST_CONSOLE root=LABEL=root rootfstype=ext4${ARCH_KERNEL_ARGS:+ $ARCH_KERNEL_ARGS}"
GRUB_TERMINAL=console
EOF

log "installing GRUB to EFI partition (removable mode)"
grub-install --target="$GRUB_TARGET" \
    --efi-directory=/boot/efi \
    --bootloader-id="$EFI_BOOT_ID" \
    --no-nvram \
    --removable
update-grub

# ---------------------------------------------------------------------------
# X server + minimal terminal session
# ---------------------------------------------------------------------------

step "pre-seed keyboard-configuration to a minimal US default" \
    sh -c '
        echo "keyboard-configuration keyboard-configuration/layoutcode select us"     | debconf-set-selections
        echo "keyboard-configuration keyboard-configuration/modelcode select pc105"   | debconf-set-selections
        echo "keyboard-configuration keyboard-configuration/variantcode select"       | debconf-set-selections
        echo "keyboard-configuration keyboard-configuration/optionscode select"       | debconf-set-selections
        echo "keyboard-configuration keyboard-configuration/xkb-keymap select us"     | debconf-set-selections
        echo "console-setup console-setup/codeset47 select Guess optimal character set" | debconf-set-selections
    '

# Install the X stack + the keyboard-configuration debconf chain that
# gives Xorg a coherent /etc/default/keyboard. Without it, Xorg falls
# back to compiling a default keymap that can fail when xkb-data ships
# newer keysyms (XF86Sos, XF86CameraAccessEnable, …) than libxkbfile
# knows about. With it, everything resolves to the pre-seeded `us`
# layout and we still get setxkbmap so the host-side KeyboardBridge can
# switch layouts at runtime.
step "apt-get install X + WM + fonts" \
    retry env DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends \
        xserver-xorg-core xserver-xorg-legacy \
        xserver-xorg-input-libinput \
        xserver-xorg-video-modesetting \
        xinit xauth \
        x11-xserver-utils x11-xkb-utils \
        keyboard-configuration console-setup \
        xkb-data \
        openbox xdotool \
        spice-vdagent \
        libgl1-mesa-dri \
        fonts-jetbrains-mono fonts-noto-color-emoji \
        libfontconfig1 libxcb1 libxkbcommon0

# Force the keyboard config Xorg picks up at start-up — empty fields
# below let setxkbmap override at runtime without conflicting with
# whatever keyboard-configuration's postinst wrote.
cat > /etc/default/keyboard <<'EOK'
XKBMODEL="pc105"
XKBLAYOUT="us"
XKBVARIANT=""
XKBOPTIONS=""
BACKSPACE="guess"
EOK

# Drop a matching Xorg input config so the server doesn't probe for
# layouts itself (which is what triggered the XF86Sos cascade) — it
# just trusts what we wrote in /etc/default/keyboard.
install -d /etc/X11/xorg.conf.d
cat > /etc/X11/xorg.conf.d/00-keyboard.conf <<'EOX'
Section "InputClass"
    Identifier "system-keyboard"
    MatchIsKeyboard "on"
    Option "XkbLayout" "us"
    Option "XkbModel" "pc105"
EndSection
EOX

# ---------------------------------------------------------------------------
# Node.js (NodeSource current LTS)
# ---------------------------------------------------------------------------

step "fetch NodeSource setup script" \
    retry curl -fsSL https://deb.nodesource.com/setup_lts.x -o /tmp/nodesource.sh
step "run NodeSource setup script (adds apt repo)" \
    retry bash /tmp/nodesource.sh
step "apt-get install nodejs" \
    retry apt-get install -y -q --no-install-recommends nodejs
log "node $(node --version), npm $(npm --version)"

# ---------------------------------------------------------------------------
# NOTE: the coding agents themselves (Claude Code, Codex, Grok CLI) and
# gcloud are NOT installed here. This script builds the redistributable
# free-software image published to dl.bromure.io — non-free software is
# installed on the user's machine by the postinstall steps declared in
# img-catalog.json (see Resources/img-catalog.json + postinstall.sh). Their
# npm installs take only versions at least 12 hours old (npm's --before);
# the socket.dev wrapper they used now needs an account token.
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# wezterm — latest GitHub release deb
# ---------------------------------------------------------------------------

# kitty has a documented --start-as=fullscreen flag, which sidestepped a
# pile of grief we hit trying to fullscreen wezterm via WM cooperation.
# xterm stays as a tiny fallback if kitty fails for any reason.
step "apt-get install kitty (+ xterm fallback)" \
    retry apt-get install -y -q --no-install-recommends kitty xterm

step "apt-get install terminal multiplexers (screen + tmux)" \
    retry apt-get install -y -q --no-install-recommends screen tmux

# bubblewrap — unprivileged sandbox / chroot helper. Useful when the
# user wants an extra layer between the agent and the rest of the VM
# even though the VM itself is already an isolation boundary.
step "apt-get install bubblewrap" \
    retry apt-get install -y -q --no-install-recommends bubblewrap

# pip + venv — agents routinely `pip install` a package (or `python3 -m venv`)
# mid-task; without them they burn turns working around "No module named pip".
# Noble's python3 is externally-managed (PEP 668): plain `pip install` still
# refuses system-wide installs, which is fine — venvs and `pip install --user
# --break-system-packages` work, and the agent knows both.
step "apt-get install python3-pip + python3-venv" \
    retry apt-get install -y -q --no-install-recommends python3-pip python3-venv

# rdate is the user's preferred clock-resync nudge after VM restore —
# VZ freezes CLOCK_REALTIME during saveMachineState, so on resume the
# guest's wall-clock is N minutes/hours behind real time until
# systemd-timesyncd notices. The path-unit + service below is
# triggered by the host writing /mnt/bromure-meta/.resume-signal.
step "apt-get install rdate" \
    retry apt-get install -y -q --no-install-recommends rdate

cat > /etc/systemd/system/bromure-resume.path <<'EOP'
[Unit]
Description=Watch for Bromure VM resume signal from host

[Path]
PathChanged=/mnt/bromure-meta/.resume-signal

[Install]
WantedBy=multi-user.target
EOP

cat > /etc/systemd/system/bromure-resume.service <<'EOS'
[Unit]
Description=Re-sync clock after Bromure VM restore
# Order after the meta-share mount so rdate doesn't race a half-
# mounted virtiofs path; nofail in fstab means if the share isn't
# present at all the unit just no-ops.
After=mnt-bromure\x2dmeta.mount
Requires=network-online.target
After=network-online.target

[Service]
Type=oneshot
# -n: NTP mode (port 123/UDP). Without it rdate uses RFC 868 which
# basically nothing serves anymore. -s: set the clock; -p would
# only print.
ExecStart=/usr/bin/rdate -n -s pool.ntp.org
EOS

systemctl enable bromure-resume.path >/dev/null 2>&1 || true

# ---------------------------------------------------------------------------
# GitHub CLI (gh) — official apt repo. Picks up ~/.config/gh/hosts.yml the
# host writes from a profile's HTTPS-token credential.
# ---------------------------------------------------------------------------

step "fetch gh apt signing key" \
    retry sh -c 'curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
        > /usr/share/keyrings/githubcli-archive-keyring.gpg'
chmod go+r /usr/share/keyrings/githubcli-archive-keyring.gpg
echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
    > /etc/apt/sources.list.d/github-cli.list
step "apt-get update (after adding gh repo)" \
    retry apt-get update -y -qq
step "apt-get install gh" \
    retry apt-get install -y -q --no-install-recommends gh

# ---------------------------------------------------------------------------
# GitLab CLI (glab) — single-binary release from gitlab.com/gitlab-org/cli.
# No apt repo upstream; we grab the latest .deb. Failure is non-fatal so a
# transient gitlab.com / GitHub-releases hiccup doesn't kill the whole base.
# Picks up ~/.config/glab-cli/config.yml the host writes from a profile's
# HTTPS-token credential.
# ---------------------------------------------------------------------------

step "install glab from latest GitLab release deb (best effort)" \
    sh -c '
        set -e
        ARCH=$(dpkg --print-architecture)
        # Resolve the latest release tag via the public API. Fall back to
        # a known-good tag if the API is rate-limited / unreachable.
        TAG=$(curl -fsSL https://gitlab.com/api/v4/projects/gitlab-org%2Fcli/releases \
              | grep -o "\"tag_name\":\"[^\"]*\"" \
              | head -1 \
              | cut -d"\"" -f4 \
              || true)
        if [ -z "$TAG" ]; then
            echo "  glab: API lookup failed, using pinned fallback v1.45.0"
            TAG="v1.45.0"
        fi
        VER=${TAG#v}
        URL="https://gitlab.com/gitlab-org/cli/-/releases/${TAG}/downloads/glab_${VER}_linux_${ARCH}.deb"
        echo "  fetching $URL"
        if curl -fsSL -o /tmp/glab.deb "$URL"; then
            dpkg -i /tmp/glab.deb || apt-get install -f -y -q
            rm -f /tmp/glab.deb
        else
            echo "  glab download failed; skipping"
        fi
    ' || true

# ---------------------------------------------------------------------------
# Cloud + Kubernetes CLIs (free-software licenses only).
# kubectl: stable release from dl.k8s.io (Apache-2.0).
# doctl: GitHub release tarball (Apache-2.0).
# awscli v2: official aws bundle (Apache-2.0, arm64 + amd64).
# azure-cli: Microsoft apt repo (MIT).
# gcloud is proprietary (Google ToS, no redistribution) — it is installed
# by an img-catalog.json postinstall step, not baked into this image.
# Each install is best-effort with `|| true` so a single failure
# doesn't take down the rest.
# ---------------------------------------------------------------------------

step "install kubectl (latest stable)" \
    sh -c '
        set -e
        ARCH=$(dpkg --print-architecture)
        case "$ARCH" in arm64|aarch64) K=arm64 ;; amd64|x86_64) K=amd64 ;; *) echo "  unsupported arch $ARCH"; exit 0 ;; esac
        STABLE=$(curl -fsSL https://dl.k8s.io/release/stable.txt)
        URL="https://dl.k8s.io/release/${STABLE}/bin/linux/${K}/kubectl"
        echo "  fetching $URL"
        curl -fsSL -o /tmp/kubectl "$URL"
        install -m 755 /tmp/kubectl /usr/local/bin/kubectl
        rm -f /tmp/kubectl
        echo "  installed kubectl ${STABLE}"
    ' || true

step "install doctl (DigitalOcean CLI, GitHub release)" \
    sh -c '
        set -e
        ARCH=$(dpkg --print-architecture)
        case "$ARCH" in arm64|aarch64) K=arm64 ;; amd64|x86_64) K=amd64 ;; *) echo "  unsupported arch $ARCH"; exit 0 ;; esac
        TAG=$(curl -fsSL https://api.github.com/repos/digitalocean/doctl/releases/latest \
              | grep -m1 "\"tag_name\"" | cut -d"\"" -f4)
        VER=${TAG#v}
        URL="https://github.com/digitalocean/doctl/releases/download/${TAG}/doctl-${VER}-linux-${K}.tar.gz"
        echo "  fetching $URL"
        TMP=$(mktemp -d)
        curl -fsSL "$URL" -o "$TMP/doctl.tar.gz"
        tar -xzf "$TMP/doctl.tar.gz" -C "$TMP"
        install -m 755 "$TMP/doctl" /usr/local/bin/doctl
        rm -rf "$TMP"
        echo "  installed doctl ${TAG}"
    ' || true

step "install awscli v2 (Amazon)" \
    sh -c '
        set -e
        ARCH=$(uname -m)
        case "$ARCH" in aarch64|arm64) K=aarch64 ;; x86_64) K=x86_64 ;; *) echo "  unsupported arch $ARCH"; exit 0 ;; esac
        URL="https://awscli.amazonaws.com/awscli-exe-linux-${K}.zip"
        echo "  fetching $URL"
        TMP=$(mktemp -d)
        curl -fsSL "$URL" -o "$TMP/awscliv2.zip"
        # awscli requires unzip — install it best-effort.
        apt-get install -y -q --no-install-recommends unzip || true
        unzip -q "$TMP/awscliv2.zip" -d "$TMP"
        "$TMP/aws/install" --update
        rm -rf "$TMP"
        echo "  installed awscli $(/usr/local/bin/aws --version 2>&1 | head -1)"
    ' || true

step "install azure-cli (Microsoft)" \
    sh -c '
        set -e
        # Azure publishes their own apt repo. Best-effort: errors are
        # logged but not fatal.
        curl -fsSL https://packages.microsoft.com/keys/microsoft.asc \
            | gpg --dearmor -o /etc/apt/keyrings/microsoft.gpg
        echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/microsoft.gpg] https://packages.microsoft.com/repos/azure-cli/ noble main" \
            > /etc/apt/sources.list.d/azure-cli.list
        apt-get update -y -qq
        apt-get install -y -q --no-install-recommends azure-cli
        # az phones telemetry to dc.services.visualstudio.com unless told
        # not to. Off for the version probe below, and off by default for
        # every shell in the shipped image (users can re-enable with
        # `az config set core.collect_telemetry=true` if they want it).
        export AZURE_CORE_COLLECT_TELEMETRY=0
        printf "export AZURE_CORE_COLLECT_TELEMETRY=0\n" \
            > /etc/profile.d/bromure-az-telemetry.sh
        chmod +x /etc/profile.d/bromure-az-telemetry.sh
        echo "  installed azure-cli $(/usr/bin/az version 2>/dev/null | head -3 | tail -1)"
    ' || true

# ---------------------------------------------------------------------------
# Default user account (ubuntu) with passwordless sudo.
# Hard-coded for now; this can later be rotated through the profile system.
# ---------------------------------------------------------------------------

if ! id ubuntu >/dev/null 2>&1; then
    useradd -m -s /bin/bash -G sudo,docker ubuntu
fi
# /home/ubuntu is mounted from the host at runtime — anything we put in
# it during install gets shadowed. We only need the empty directory and
# the right ownership so the mount point exists.
chown ubuntu:ubuntu /home/ubuntu

echo "ubuntu ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/90-ubuntu
chmod 440 /etc/sudoers.d/90-ubuntu

# Welcome banner is now printed once per session by .bashrc itself
# (which the host writes to the home share at profile-create time). The
# old /etc/profile.d/bromure-init.sh + /home/ubuntu/.bash_profile path
# is gone — both would be shadowed by the home virtiofs mount anyway.

# bromure-open: tiny script kitty (and anything else) calls to open URLs
# on the macOS host instead of inside the VM. Drops a file into the
# bromure-outbox virtiofs share; the host polls + relays to NSWorkspace.
cat > /usr/local/bin/bromure-open <<'EOO'
#!/bin/sh
# Usage: bromure-open <URL>
# Sends the URL to the macOS host's default browser via the outbox share.
URL="$1"
[ -z "$URL" ] && exit 1
OUTBOX=/mnt/bromure-outbox
if [ ! -d "$OUTBOX" ]; then
    echo "bromure-open: outbox share not mounted; cannot relay $URL" >&2
    exit 2
fi
# The relay's own folder when the host made one: a sandboxed agent may
# write there and nowhere else in the outbox.
DIR="$OUTBOX/urls"
[ -d "$DIR" ] || DIR="$OUTBOX"
# Unique filename per call so concurrent opens don't collide.
F="$DIR/url-$(date +%s)-$$-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n').txt"
if ! { printf '%s\n' "$URL" > "$F"; } 2>/dev/null; then
    echo "bromure-open: cannot write $DIR to relay $URL (a sandboxed agent may write only $OUTBOX/urls, which the host creates)" >&2
    exit 2
fi
EOO
chmod +x /usr/local/bin/bromure-open

# xdg-open / $BROWSER shim. CLIs that "open a browser" (the `open` npm
# package used by agent OAuth logins like grok-cli call `xdg-open <url>`;
# others honour $BROWSER) otherwise hit nothing inside the VM — the login
# "claims to open a browser" but nothing appears. Route both to the host.
ln -sf /usr/local/bin/bromure-open /usr/local/bin/xdg-open
mkdir -p /etc/profile.d
printf 'export BROWSER=/usr/local/bin/bromure-open\n' > /etc/profile.d/bromure-browser.sh
chmod +x /etc/profile.d/bromure-browser.sh

# ---------------------------------------------------------------------------
# Auto-login on tty1 → startx → wezterm fullscreen, no WM.
# ---------------------------------------------------------------------------

log "configuring auto-login + X startup (system-wide)"

# Tell xorg to use modesetting on virtio-gpu (DRI/KMS path). Without this,
# X auto-detection can't find a screen on Apple Virtualization framework's
# virtio-gpu device and bails with "no screens found".
install -d /etc/X11/xorg.conf.d
cat > /etc/X11/xorg.conf.d/10-virtio.conf <<'EOX'
Section "Device"
  Identifier "virtio"
  Driver "modesetting"
EndSection

Section "ServerFlags"
  Option "DRI2" "true"
EndSection
EOX

# Allow non-root to start X (startx from .bash_profile).
install -d /etc/X11
cat > /etc/X11/Xwrapper.config <<'EOW'
allowed_users=anybody
needs_root_rights=yes
EOW

# Make sure ubuntu can talk to /dev/dri/card0 + /dev/fb0.
usermod -a -G video,input,tty ubuntu

install -d /etc/systemd/system/getty@tty1.service.d
cat > /etc/systemd/system/getty@tty1.service.d/autologin.conf <<'EOG'
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin ubuntu --noclear %I $TERM
EOG

# Defense-in-depth: if the host hasn't pre-populated /home/ubuntu (e.g.
# someone runs the VM without going through ProfileStore), give the
# guest a bare-minimum .bash_profile via /etc/skel. The host's own
# version (written by Profile.prepareHomeDirectory) additionally
# bootstraps the bromure-agentd systemd unit. Boot is headless (plan
# phase 3): X11/kitty remain installed but nothing starts them.
install -d /etc/skel
cat > /etc/skel/.bash_profile <<'EOB'
[ -f "$HOME/.bashrc" ] && . "$HOME/.bashrc"
EOB

# The guest agent as a baked, enabled unit (imageVersion >= 201): systemd
# starts it from the meta share on every boot, so a fresh system disk needs
# no host-written .bash_profile — and no virtiofs mount at /home/ubuntu —
# to bootstrap it; the agent then mounts the ext4 home image itself and
# applies the workspace hostname from the meta share. Keep the text
# byte-identical with bromure-agentd.py's _UNIT_CONTENT: the agent converges
# an older unit to this exact text (the legacy .bash_profile bootstrap,
# Profile.bashProfileContent, writes a unit that starts the agent directly,
# for images that predate the launcher). It starts as soon as the meta share
# is mounted (the mount unit below mounts it in the boot's first moments,
# ahead of the fstab's ordering), at a raised priority, and waits itself for
# the boot gate (bromure-boot-gate.service: local file systems mounted, /tmp
# emptied) before doing anything. bromure-early.service does, as root and
# meanwhile, what the boot needs root for (the NIC's MTU, the home disk's
# mount in the plain case). These units and early-root.sh are byte-identical
# with the agent's _GATE_UNIT_CONTENT, _META_MOUNT_UNIT_CONTENT,
# _EARLY_UNIT_CONTENT and _EARLY_ROOT_CONTENT.
# Conflicts/Before=shutdown.target keep it stopped at shutdown.
# ConditionPathExists: a VM booted without the meta share simply skips it.
# The launcher the unit starts: the agent from the meta share with its
# bytecode cached on this disk (byte-identical with bromure-agentd.py's
# _LAUNCHER_CONTENT, which the agent converges too), and the cache
# directory, the agent's to write.
install -d -m 0755 /usr/local/lib/bromure
install -d -m 0755 -o ubuntu -g ubuntu /var/cache/bromure-agentd
cat > /usr/local/lib/bromure/agentd-launch.py <<'EOP'
# Managed by Bromure (bromure-agentd's _LAUNCHER_CONTENT, setup.sh): starts
# the guest agent from the meta share with its bytecode cached on this disk.
# Python never caches the script it is started with, and compiling the agent
# is ~50 ms of every boot. Keyed by the source's sha256 and this Python
# (the host restages the file each launch, so not by mtime); on any trouble
# the source is simply compiled, as running it directly would.
#
# The unit starts this in the boot's first moments, at a raised priority, for
# an agent that knows it (it names BROMURE_AGENTD_EARLY). An agent that
# doesn't (an older host staged it) gets here what its own unit gave it: the
# default priority, and a start after basic.target and network.target.
import hashlib, marshal, os, sys
P = "/mnt/bromure-meta/bromure-agentd.py"
CACHE = "/var/cache/bromure-agentd/agentd.bin"
GATE = "/run/bromure-boot-gate"
SYSTEMCTL = "/usr/bin/systemctl"
with open(P, "rb") as f:
    src = f.read()
if b"BROMURE_AGENTD_EARLY" not in src:
    import subprocess, time
    try:
        os.setpriority(os.PRIO_PROCESS, 0, 0)
    except OSError:
        pass
    os.environ.pop("BROMURE_AGENTD_EARLY", None)
    for _ in range(600):
        try:
            if os.path.exists(GATE) and subprocess.run(
                    [SYSTEMCTL, "is-active", "basic.target", "network.target"],
                    stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                    timeout=10).stdout.split() == [b"active", b"active"]:
                break
        except Exception:
            pass
        time.sleep(0.1)
key = (hashlib.sha256(src).hexdigest() + " " + sys.version).encode()
code = None
try:
    with open(CACHE, "rb") as f:
        if f.readline().rstrip(b"\n") == key:
            code = marshal.load(f)
except Exception:
    code = None
if code is None:
    code = compile(src, P, "exec")
    try:
        tmp = CACHE + ".%d" % os.getpid()
        with open(tmp, "wb") as f:
            f.write(key + b"\n")
            marshal.dump(code, f)
        os.replace(tmp, CACHE)
    except Exception:
        pass
main = sys.modules["__main__"]
main.__file__ = P
sys.argv[0] = P
del src, f
exec(code, main.__dict__)
EOP
chmod 0644 /usr/local/lib/bromure/agentd-launch.py
mkdir -p /etc/modules-load.d
cat > /etc/modules-load.d/bromure.conf <<'EOL'
# Managed by Bromure: the host channel (vsock) the guest agent connects through.
vmw_vsock_virtio_transport
EOL
cat > /usr/local/lib/bromure/early-root.sh <<'EOE'
#!/bin/sh
# Managed by Bromure (bromure-agentd's _EARLY_ROOT_CONTENT, setup.sh): what a
# boot needs root for, done once by systemd while the agent is still starting,
# so the agent's own boot needs no sudo (each call ~20 ms this early).
#   - the NIC's MTU, from the meta share (before the link comes up);
#   - the home disk mounted, only in the plain case: ext4 mode, no virtiofs
#     home attached, the disk labelled bromure-home, ext4, clean, its journal
#     replayed. Anything else (blank, dirty, a migration) is the agent's,
#     which formats, repairs and migrates as before. So is the home when
#     the staged agent is one from before this script.
# What it found goes to /run/bromure-early-home for the agent.
M=/mnt/bromure-meta
NL='
'
mtu=1280
if [ -r "$M/mtu" ] && read -r m < "$M/mtu"; then
    case "$m" in ''|*[!0-9]*) ;; *) mtu=$m ;; esac
fi
for n in /sys/class/net/eth* /sys/class/net/en*; do
    [ -e "$n/device" ] || continue
    cur=; read -r cur < "$n/mtu" || true
    [ "$cur" = "$mtu" ] || ip link set dev "${n##*/}" mtu "$mtu" || true
    break
done

mode=; [ -r "$M/home.mode" ] && read -r mode < "$M/home.mode"
[ "$mode" = ext4 ] || exit 0
[ -d "$M/virtiofs-tags" ] && [ ! -e "$M/virtiofs-tags/bromure-home" ] || exit 0
# An agent from before the early start (an older host staged it) expects to
# find the disk unmounted: it checks, mounts and grows it itself.
grep -q -m1 -F BROMURE_AGENTD_EARLY "$M/bromure-agentd.py" 2>/dev/null || exit 0
while read -r _ _ _ _ mp _; do
    [ "$mp" = /home/ubuntu ] && exit 0
done < /proc/self/mountinfo
for b in /sys/block/*; do
    d=${b##*/}
    case "$d" in loop*|ram*|zram*|dm-*|sr*|nbd*|md*|fd*) continue ;; esac
    part=; for p in "$b"/*/partition; do [ -e "$p" ] && part=1; done
    [ -z "$part" ] || continue
    info=$(blkid -p -o export "/dev/$d" 2>/dev/null) || continue
    case "$NL$info$NL" in *"${NL}LABEL=bromure-home$NL"*) ;; *) continue ;; esac
    case "$NL$info$NL" in *"${NL}TYPE=ext4$NL"*) ;; *) exit 0 ;; esac
    fs=$(dumpe2fs -h "/dev/$d" 2>/dev/null | sed -n -e 's/^Filesystem state: */FS_STATE=/p' \
        -e 's/^Filesystem features: */FS_FEATURES=/p' -e 's/^Block count: */FS_BLOCKS=/p' \
        -e 's/^Block size: */FS_BLOCK_SIZE=/p')
    case "$NL$fs$NL" in *"${NL}FS_STATE=clean$NL"*) ;; *) exit 0 ;; esac
    case "$fs" in *needs_recovery*) exit 0 ;; esac
    mount -o noatime "/dev/$d" /home/ubuntu || exit 0
    sectors=0; read -r sectors < "$b/size" || true
    {
        echo "DEV=/dev/$d"
        echo "$info"
        echo "BLKID_RC=0"
        echo "DEV_BYTES=$((sectors * 512))"
        echo "$fs"
    } > /run/bromure-early-home.tmp && mv -f /run/bromure-early-home.tmp /run/bromure-early-home
    exit 0
done
exit 0
EOE
chmod 0755 /usr/local/lib/bromure/early-root.sh
cat > /etc/systemd/system/bromure-early.service <<'EOY'
[Unit]
Description=Bromure early boot setup (NIC MTU, the home disk)
DefaultDependencies=no
After=mnt-bromure\x2dmeta.mount
Before=bromure-boot-gate.service shutdown.target
Conflicts=shutdown.target
ConditionPathExists=/mnt/bromure-meta/bromure-agentd.py
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh /usr/local/lib/bromure/early-root.sh
EOY
cat > /usr/local/lib/bromure/end-sessions.sh <<'EOS'
#!/bin/sh
# Managed by Bromure (bromure-agentd's _END_SESSIONS_CONTENT, setup.sh): at
# shutdown, the agents and terminals end before the home is unmounted.
# They live in the guest agent's cgroup and outlive it on purpose
# (KillMode=process, for its upgrades). Left to systemd's last step, one
# that ignores SIGTERM held it for 90 s: the host cut the VM off first,
# with the home still mounted and its last writes in memory only. Under
# the strict sandbox they run in its supervisor's cgroup instead, whose
# unit isn't ordered against the mounts either.
CGS="/sys/fs/cgroup/system.slice/bromure-agentd.service /sys/fs/cgroup/system.slice/bromure-sandboxd.service/bromure-sandbox"
case "$(systemctl is-system-running 2>/dev/null)" in
    initializing|starting|running|degraded|maintenance) exit 0 ;;
esac
# The guest agent first, or it reports every session as closed.
i=0
while [ $i -lt 20 ]; do
    case "$(systemctl show -p MainPID --value bromure-agentd.service 2>/dev/null)" in ''|0) break ;; esac
    sleep 0.1; i=$((i + 1))
done
alive() {
    for cg in $CGS; do grep -q '^populated 1' "$cg/cgroup.events" 2>/dev/null && return 0; done
    return 1
}
alive || exit 0
for p in $(for cg in $CGS; do find "$cg" -name cgroup.procs -exec cat {} + 2>/dev/null; done); do
    kill -TERM "$p" 2>/dev/null; kill -CONT "$p" 2>/dev/null
done
i=0
while [ $i -lt 30 ] && alive; do sleep 0.1; i=$((i + 1)); done
if alive; then
    echo "bromure: ending what ignored SIGTERM"
    for cg in $CGS; do [ -e "$cg/cgroup.kill" ] && echo 1 > "$cg/cgroup.kill"; done
    i=0
    while [ $i -lt 10 ] && alive; do sleep 0.1; i=$((i + 1)); done
fi
exit 0
EOS
chmod 0755 /usr/local/lib/bromure/end-sessions.sh
cat > /etc/systemd/system/bromure-sessions.service <<'EON'
[Unit]
Description=Bromure sessions (ended at shutdown, before the home is unmounted)
DefaultDependencies=no
After=home-ubuntu.mount mnt-bromure\x2doutbox.mount mnt-bromure\x2dshare\x2d1.mount mnt-bromure\x2dshare\x2d2.mount mnt-bromure\x2dshare\x2d3.mount mnt-bromure\x2dshare\x2d4.mount mnt-bromure\x2dshare\x2d5.mount mnt-bromure\x2dshare\x2d6.mount mnt-bromure\x2dshare\x2d7.mount mnt-bromure\x2dshare\x2d8.mount
Conflicts=shutdown.target
Before=shutdown.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStop=/bin/sh /usr/local/lib/bromure/end-sessions.sh
TimeoutStopSec=8
EON
cat > /etc/systemd/system/bromure-boot-gate.service <<'EOG'
[Unit]
Description=Bromure boot gate (local file systems mounted, /tmp emptied)
DefaultDependencies=no
Wants=bromure-sessions.service
After=local-fs.target systemd-tmpfiles-setup.service bromure-early.service
Conflicts=shutdown.target
Before=shutdown.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/bin/touch /run/bromure-boot-gate
EOG
cat > '/etc/systemd/system/mnt-bromure\x2dmeta.mount' <<'EOM'
[Unit]
Description=Bromure meta share (mounted early: the guest agent starts from it)
DefaultDependencies=no
Conflicts=umount.target
Before=local-fs.target umount.target
[Mount]
What=bromure-meta
Where=/mnt/bromure-meta
Type=virtiofs
Options=ro
EOM
cat > /etc/systemd/system/bromure-agentd.service <<'EOU'
[Unit]
Description=Bromure guest agent daemon
DefaultDependencies=no
Wants=bromure-boot-gate.service bromure-early.service
After=mnt-bromure\x2dmeta.mount systemd-journald.socket
Conflicts=shutdown.target
Before=shutdown.target
StartLimitIntervalSec=0
ConditionPathExists=/mnt/bromure-meta/bromure-agentd.py
[Service]
Type=simple
User=ubuntu
Nice=-15
Environment=BROMURE_AGENTD_EARLY=1
ExecStart=/usr/bin/python3 -s /usr/local/lib/bromure/agentd-launch.py
Restart=always
RestartSec=1
KillMode=process
TimeoutStopSec=5
[Install]
WantedBy=multi-user.target
EOU
systemctl enable bromure-agentd.service >/dev/null 2>&1 || true

# binfmt_misc mounted by sysinit.target, not on first access: crossed in the
# middle of the boot, its automount held systemd-binfmt, networkd and
# resolved for ~0.8 s about one boot in ten (bromure-agentd's
# _BINFMT_MOUNT_WANT keeps older images in step).
systemctl enable proc-sys-fs-binfmt_misc.mount >/dev/null 2>&1 || true

# dockerd and containerd start when docker is first used (docker.socket),
# not at every boot: a workspace that never runs a container doesn't pay
# their memory and boot-time CPU. The agent starts dockerd after boot when a
# container has a restart policy (task_docker_autostart).
systemctl disable docker.service containerd.service >/dev/null 2>&1 || true
systemctl enable docker.socket >/dev/null 2>&1 || true

# System-wide xinitrc — startx falls back to this when ~/.xinitrc is
# missing (which it always is here, since /home/ubuntu mounts empty from
# the host on first boot until prepareHomeDirectory writes dotfiles).
install -d /etc/X11/xinit
cat > /etc/X11/xinit/xinitrc <<'EOX'
#!/bin/sh
exec > /tmp/xinitrc.log 2>&1
set -x

xsetroot -solid '#0d1117'
xset s off -dpms

# Force mesa software rendering — virtio-gpu's GL stack under VZ isn't
# reliable enough for kitty's 3.3 core profile requirement.
export LIBGL_ALWAYS_SOFTWARE=1

openbox &
sleep 0.3

# Wait briefly for spice-vdagentd's listening socket — the per-session
# spice-vdagent client just exits if the daemon isn't up yet, which
# silently breaks the kitty CLIPBOARD ↔ NSPasteboard bridge.
for i in 1 2 3 4 5 6 7 8 9 10; do
    [ -S /run/spice-vdagentd/spice-vdagent-sock ] && break
    sleep 0.2
done
spice-vdagent &
sleep 0.2

# Restart kitty in a loop — closing it (e.g. exiting the agent shell)
# shouldn't drop us to a different terminal stacked beneath. Bail to
# xterm only if kitty repeatedly fails to start at all.
RETRIES=0
while [ $RETRIES -lt 5 ]; do
    kitty --start-as=fullscreen
    EXIT=$?
    echo "kitty exited with $EXIT (attempt $((RETRIES+1)))"
    if [ $EXIT -eq 0 ]; then
        # Clean exit (user really meant to close it). Exit the X session.
        exit 0
    fi
    RETRIES=$((RETRIES+1))
    sleep 1
done

echo "kitty failed to stay up after 5 attempts — falling back to xterm"
exec xterm -fullscreen -fa 'JetBrains Mono' -fs 14 -bg '#0d1117' -fg '#c9d1d9'
EOX
chmod +x /etc/X11/xinit/xinitrc

# System-wide openbox config (lives under /etc/xdg, openbox falls back
# to it when no per-user file exists).
install -d /etc/xdg/openbox
cat > /etc/xdg/openbox/rc.xml <<'EOO'
<?xml version="1.0" encoding="UTF-8"?>
<openbox_config xmlns="http://openbox.org/3.4/rc">
  <applications>
    <application class="*">
      <decor>no</decor>
      <focus>yes</focus>
    </application>
  </applications>
</openbox_config>
EOO

install -d /etc/xdg/kitty
# System-wide kitty config (kitty also looks at /etc/xdg/kitty before
# the user file). Heredoc unquoted so ${KITTY_FONT_SIZE} interpolates.
cat > /etc/xdg/kitty/kitty.conf <<EOK
font_family       JetBrains Mono
font_size         ${KITTY_FONT_SIZE}
background        #0d1117
foreground        #c9d1d9
cursor_blink_interval 0
hide_window_decorations yes
window_padding_width 16
enable_audio_bell no
remember_window_size no

# Render-loop throttling. kitty runs against Mesa llvmpipe in this
# image (LIBGL_ALWAYS_SOFTWARE=1 in xinitrc), so every frame is pure
# CPU. Cap to the X refresh and back off the per-frame floor + the
# PTY-coalesce window so bursty output doesn't pin a core. The per-
# profile config written by the host (TerminalAppDefaults) mirrors
# these; this file is just the fallback when no profile is loaded.
sync_to_monitor yes
repaint_delay 16
input_delay 10
update_check_interval 0

# macOS muscle memory: ⌘C / ⌘V come through as Super + C / V because the
# host's VZVirtualMachineView is set to capturesSystemKeys = true. Also
# keep the default Ctrl+Shift+C/V working for muscle memory the other way.
map super+c    copy_to_clipboard
map super+v    paste_from_clipboard
map super+a    select_all
map super+t    new_tab
map super+w    close_tab
map super+shift+left previous_tab
map super+shift+right next_tab
map super+plus change_font_size all +2.0
map super+minus change_font_size all -2.0
map super+0    change_font_size all 0

# Send URL clicks to the macOS host's default browser instead of
# trying to open them inside the headless VM.
open_url_with /usr/local/bin/bromure-open
EOK

# DHCP on the single virtio NIC.
cat > /etc/systemd/network/10-eth.network <<'EON'
[Match]
Name=en* eth*

[Network]
DHCP=yes
EON
# systemd-networkd ships as part of `systemd`; systemd-resolved is its own
# package (added above). `systemctl enable` will return non-zero if a unit
# is missing — guard with || true so we don't fail the whole chroot.
systemctl enable systemd-networkd systemd-resolved >/dev/null 2>&1 || true
ln -sf /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf

# spice-vdagentd is the *system* half of the SPICE clipboard bridge — it
# owns /dev/virtio-ports/com.redhat.spice.0 and exposes a Unix socket that
# the per-X-session `spice-vdagent` client (started from xinitrc) connects
# to. Debian/Ubuntu's apt postinst usually flags it for enable, but inside
# our debootstrap chroot that path doesn't always fire; without this the
# kitty `super+c → CLIPBOARD selection` chain has no channel to the host
# NSPasteboard and copy/paste appears broken on a fresh install.
systemctl enable spice-vdagentd.socket spice-vdagentd.service >/dev/null 2>&1 || true

# Slim the image down a bit.
log "cleaning up apt caches"
apt-get clean
rm -rf /var/lib/apt/lists/*
rm -f /tmp/nodesource.sh /tmp/bromure-build.env

# The bake-time proxy config points at the host's MITM listener
# (192.168.64.1:<port>) which only exists while we're baking. Leaving
# it in the final image would make every `apt update` in the user's
# VM try to talk to a port that isn't there.
rm -f /etc/apt/apt.conf.d/99-bromure-proxy

log "chroot phase complete"
CHROOT_EOF

# ---------------------------------------------------------------------------
# Scrub free space before teardown. Files deleted during the bake (apt
# archives, extracted tarballs) otherwise survive as free-but-nonzero
# blocks in the raw image — largely already-compressed payload that
# inflates base.img.gz (halved the browser image's download). fstrim
# punches the freed blocks out as host-side holes (Virtualization.framework
# passes virtio-blk discard through — verified on the browser bake); if
# that ever stops working, fill free space with zeros instead so it at
# least compresses to nothing (the dd is EXPECTED to end on ENOSPC).
# The ESP stays as-is: vfat has no FITRIM and its few MB never churn.
# ---------------------------------------------------------------------------
log "trimming free space on target"
if chroot /mnt fstrim -v /; then
    log "free space trimmed"
else
    log "fstrim unsupported - zero-filling free space"
    dd if=/dev/zero of=/mnt/.zerofill bs=4M 2>/dev/null || true
    sync
    rm -f /mnt/.zerofill
fi

# ---------------------------------------------------------------------------
# Tear down chroot mounts and unmount target.
# ---------------------------------------------------------------------------

log "unmounting target"
umount /mnt/dev/pts || true
umount /mnt/dev     || true
umount /mnt/proc    || true
umount /mnt/sys     || true
umount /mnt/boot/efi
umount /mnt
sync

# Final integrity gate: force-check the filesystem we just built. If the
# guest kernel hit any ext4 trouble during the bake it set the error
# flag in the superblock, which would otherwise force a repair on the
# user's FIRST boot ("contains a file system with errors, check
# forced"). -p auto-fixes what's safe and clears the flag; exit >= 4
# means real, uncorrected damage — fail the bake rather than ship it.
log "running final e2fsck on $TARGET_ROOT"
e2fsck -f -p "$TARGET_ROOT" || {
    rc=$?
    if [ "$rc" -ge 4 ]; then
        fail "e2fsck found uncorrectable errors on $TARGET_ROOT (exit $rc)"
    fi
    log "e2fsck corrected issues (exit $rc)"
}

log "all done"
echo "SANDBOX_SETUP_DONE"
