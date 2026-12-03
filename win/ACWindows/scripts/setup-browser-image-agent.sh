#!/usr/bin/env bash
# Setup of a linux-kvm-amd64 Jenkins agent for Jenkinsfile.browser-image-amd64,
# on top of Jenkinsfile.image-amd64's (KVM, Docker, node). The job's Agent
# setup stage runs it each time through `sudo -n` (the agent's account needs
# passwordless sudo); by hand, as root from a checkout, naming the account
# the agent runs as:
#
#   sudo bash win/ACWindows/scripts/setup-browser-image-agent.sh <agent user>
#
# It installs qemu-img (the VHDX) and qemu-system-x86 (the boot check),
# creates /opt/bromure-browser-image-ci (the job's own unpack of the .deb, so
# it never races Jenkinsfile.image-amd64's /opt/bromure-image-ci) owned by
# that user, and loads the package's AppArmor profile for that path (Ubuntu
# lets only programs with a profile create the user namespaces that passt's
# and virtiofsd's sandboxes need). Re-running it is harmless.
set -euo pipefail

user="${1:?usage: setup-browser-image-agent.sh <agent user>}"
[ "$(id -u)" = 0 ] || { echo "run it as root (sudo)"; exit 1; }
id "$user" >/dev/null 2>&1 || { echo "no user $user"; exit 1; }
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
profile="$here/linux/packaging/apparmor/bromure-ac"
[ -s "$profile" ] || { echo "run it from a checkout (no $profile)"; exit 1; }
CI_ROOT=/opt/bromure-browser-image-ci

if ! command -v qemu-img >/dev/null || ! command -v qemu-system-x86_64 >/dev/null; then
    # Waits for another apt (unattended-upgrades) rather than failing.
    DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 install -y -q --no-install-recommends qemu-utils qemu-system-x86 \
        || { apt-get -o DPkg::Lock::Timeout=600 update -q && DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 install -y -q --no-install-recommends qemu-utils qemu-system-x86; }
fi
install -d -o "$user" -g "$(id -gn "$user")" -m 0755 "$CI_ROOT"
sed -e "s|/usr/lib/bromure-ac|$CI_ROOT/usr/lib/bromure-ac|g" \
    -e 's|profile bromure-ac-|profile bromure-browser-image-ci-|' \
    -e 's|local/bromure-ac-|local/bromure-browser-image-ci-|' \
    "$profile" > /etc/apparmor.d/bromure-browser-image-ci
apparmor_parser -r -T -W /etc/apparmor.d/bromure-browser-image-ci
echo "ok: $(qemu-img --version | head -1); $CI_ROOT owned by $user; AppArmor profile bromure-browser-image-ci loaded"
