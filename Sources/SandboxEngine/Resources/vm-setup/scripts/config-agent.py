#!/usr/bin/python3 -u
"""Bromure config agent — runs inside the guest VM at boot.

Listens on vsock port 5000 for a JSON config from the host, then:
  1. Mounts the profile disk (if persistent)
  2. Writes chrome-env
  3. Starts services (DNS, proxy, WARP teardown, webcam, CAs)
  4. Touches chrome-ready to unblock xinitrc
  5. Exits

This replaces serial-based config delivery for lower latency.
"""

import json
import os
import re
import socket
import stat
import struct
import subprocess
import sys
import time

VSOCK_PORT = 5000
HOST_CID = 2

# VPN NIC MTU. VPN traffic tunnels over eth0 and needs headroom the default
# 1280 DHCP floor denies it (WARP MASQUE collapses at 1280). config-agent
# writes NIC_MTU_MARKER for VPN profiles; the dhclient exit-hook re-asserts
# this after dhclient re-applies the DHCP MTU on each lease event.
VPN_NIC_MTU = 1400
NIC_MTU_MARKER = "/tmp/bromure/nic-mtu"

# Non-default user-data-dir for ephemeral (non-persistent) Google Chrome
# sessions. Branded Chrome refuses --remote-debugging-port on the default
# dir; a persistent profile already supplies its own dir. Lives only for
# the VM's lifetime.
EPHEMERAL_CHROME_DIR = "/home/chrome/.bromure-chrome"


def squid_launch_command(cmdline):
    """Keep the private candidate explicit; never silently fall back on error."""
    values = [word.split('=', 1)[1] for word in cmdline.split()
              if word.startswith('bromure.experimental_async_squid=')]
    if values and values != ['1']:
        raise ValueError('invalid async Squid experimental boot opt-in')
    if values:
        candidate = '/usr/local/bin/async-squid-launch.py'
        if not os.path.isfile(candidate) or not os.access(candidate, os.X_OK):
            raise RuntimeError('private async Squid candidate is not installed')
        return [candidate]
    return ["proxychains4", "-q", "-f", "/etc/proxychains/proxychains.conf",
            "squid", "-N", "-f", "/etc/squid/squid.conf"]


def run(cmd, check=False):
    """Run a shell command, return (returncode, stdout)."""
    r = subprocess.run(cmd, shell=True, capture_output=True, text=True)
    if check and r.returncode != 0:
        print(f"config-agent: FAILED: {cmd}\n  stderr: {r.stderr.strip()}", file=sys.stderr)
    return r.returncode, r.stdout.strip()


def mount_profile_disk(cfg):
    """Mount virtio-fs share and loop-mount the profile disk."""
    mount_point = cfg.get("profileMount")
    disk_key = cfg.get("profileDiskKey")
    if not mount_point:
        return

    run("modprobe loop 2>/dev/null")
    device = cfg.get("profileDiskDevice")
    if device:
        # Windows hosts attach the profile's disk itself (a SCSI disk), not a
        # file on a virtiofs share; losetup and mount -o loop take a block
        # device as well, so the rest is the same. "scsi-lun:N": the SCSI
        # disk at that LUN (the scan can name sdX out of order).
        if device.startswith("scsi-lun:"):
            lun = device.split(":", 1)[1]
            found = None
            for _ in range(50):
                for d in sorted(os.listdir("/sys/block")):
                    link = f"/sys/block/{d}/device"
                    if d.startswith("sd") and os.path.exists(link) \
                            and os.path.basename(os.path.realpath(link)).split(":")[-1] == lun:
                        found = "/dev/" + d
                if found:
                    break
                time.sleep(0.1)
            if not found:
                print(f"[config-agent] profile disk: no SCSI disk at LUN {lun}", flush=True)
                return
            device = found
        disk_path = device
    else:
        # Ensure kernel modules and mount point exist (on-boot.sh may not have run yet)
        run("modprobe virtiofs 2>/dev/null")
        os.makedirs("/mnt/share", exist_ok=True)
        run("mount -t virtiofs share /mnt/share", check=True)
        disk_path = "/mnt/share/profile.img"

    if disk_key:
        # Encrypted: LUKS
        rc, loop = run("losetup -f")
        run(f"losetup {loop} {disk_path}", check=True)
        # Format if not already LUKS
        rc, _ = run(f"cryptsetup isLuks {loop}")
        key_bytes = disk_key.encode()
        if rc != 0:
            subprocess.run(["cryptsetup", "luksFormat", "--batch-mode", loop, "-"],
                           input=key_bytes, check=True, capture_output=True)
        subprocess.run(["cryptsetup", "open", loop, "profile_data", "-"],
                       input=key_bytes, check=True, capture_output=True)
        os.makedirs(mount_point, exist_ok=True)
        rc, _ = run("blkid /dev/mapper/profile_data")
        if rc != 0:
            run("mkfs.ext4 -q /dev/mapper/profile_data", check=True)
        run(f"mount /dev/mapper/profile_data {mount_point}", check=True)
        run(f"chown chrome:chrome {mount_point}")
    else:
        # Unencrypted
        os.makedirs(mount_point, exist_ok=True)
        rc, _ = run(f"blkid {disk_path}")
        if rc != 0:
            run(f"mkfs.ext4 -q {disk_path}", check=True)
        run(f"mount -o loop {disk_path} {mount_point}", check=True)
        run(f"chown chrome:chrome {mount_point}")

    # Clear Chromium's profile lock from the previous session. The lock
    # symlink encodes hostname-pid; when the hostname matches, Chromium
    # cleans a stale lock itself (dead pid), but a mismatched hostname
    # reads as "profile in use on another computer" and it refuses to
    # start — the Alpine guests were `localhost`, this image is
    # `bromure`, so every persistent profile carried across the upgrade
    # insta-exited Chromium until xinitrc's crash-loop heuristic
    # quarantined the profile into disabled-prefs.* (looked like lost
    # bookmarks/history). A same-hostname lock with a recycled live pid
    # fails the same way. We just booted, so no Chromium is running and
    # persistent profiles are single-session — always safe to clear.
    for lock in ("SingletonLock", "SingletonSocket", "SingletonCookie"):
        try:
            os.unlink(os.path.join(mount_point, lock))
        except FileNotFoundError:
            pass
        except OSError as e:
            print(f"config-agent: profile lock cleanup: {lock}: {e}", file=sys.stderr)


def write_custom_cas(cas):
    """Write custom root CA certificates to disk."""
    if not cas:
        return 0
    os.makedirs("/tmp/bromure/custom-cas", exist_ok=True)
    for i, pem in enumerate(cas):
        with open(f"/tmp/bromure/custom-cas/ca-{i}.crt", "w") as f:
            f.write(pem)
    return len(cas)


def write_bromure_version(cfg):
    """Drop the host-supplied appVersion at a known guest-side path so
    later hooks (notably the EV native-messaging stub) can report
    `Bromure-<version>` as the device identity to Google, without
    us having to touch the kernel hostname. Changing the real
    hostname mid-boot races X's Xauthority setup; this file doesn't.
    """
    version = (cfg.get("appVersion") or "").strip()
    if not version:
        return
    os.makedirs("/tmp/bromure", exist_ok=True)
    with open("/tmp/bromure/app-version", "w") as f:
        f.write(version)


def install_managed_mtls(mtls):
    """Drop the managed-profile mTLS material on disk and import it into
    the chrome user's NSS database. No-op if the host didn't send any."""
    if not mtls:
        return
    cert_pem = mtls.get("certPem")
    key_pem = mtls.get("keyPem")
    ca_pem = mtls.get("caPem")
    if not cert_pem or not key_pem or not ca_pem:
        return
    os.makedirs("/tmp/bromure/mtls", exist_ok=True)
    for fn, data in [("cert.pem", cert_pem), ("key.pem", key_pem), ("ca.pem", ca_pem)]:
        with open(f"/tmp/bromure/mtls/{fn}", "w") as f:
            f.write(data)
    os.chmod("/tmp/bromure/mtls/key.pem", 0o600)
    rc, out = run("/usr/local/bin/install-mtls.sh")
    if rc != 0:
        print(f"config-agent: install-mtls.sh failed (rc={rc}): {out}", file=sys.stderr)

    # Long-lived reload agent: dials the host on vsock 5320 and waits
    # for live cert rotations. Only spawned for managed sessions (we're
    # already inside `if not mtls: return`-guarded install flow). Runs
    # detached so config-agent can still exit cleanly.
    try:
        subprocess.Popen(
            ["/usr/local/bin/mtls-reload-agent.py"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
    except Exception as e:
        print(f"config-agent: mtls-reload-agent spawn failed: {e}", file=sys.stderr)

    # Tell Chromium to auto-select this leaf for the analytics URL so the
    # browser doesn't pop its cert-picker dialog whenever the managed
    # profile hits the endpoint. Only the managed-profile NSS db has a
    # client cert, and this policy file only gets written when the host
    # sent managed-profile mTLS material — default (unmanaged) sessions
    # never see it.
    auto_select_url = mtls.get("autoSelectURL")
    if auto_select_url:
        write_chromium_mtls_policy(auto_select_url)


def write_chromium_mtls_policy(url):
    """Write a Chromium managed-policy file that auto-selects the
    Bromure leaf cert for the analytics URL so Chromium never prompts.
    Merges with the static bromure.json at runtime (Chromium unions
    all JSON files under /etc/chromium/policies/managed/)."""
    policies_dir = "/etc/chromium/policies/managed"
    os.makedirs(policies_dir, exist_ok=True)

    # AutoSelectCertificateForUrls entries are *stringified* JSON per
    # Chromium's schema — a nested object, not a nested string, gets
    # silently ignored. Empty filter matches any cert in the NSS db;
    # the db only contains our leaf.
    auto_select_entry = json.dumps(
        {"pattern": url, "filter": {}}, separators=(",", ":"))

    policy = {
        "AutoSelectCertificateForUrls": [auto_select_entry],
    }
    path = f"{policies_dir}/bromure-mtls.json"
    with open(path, "w") as f:
        json.dump(policy, f)
    os.chmod(path, 0o644)


# Stable Chromium extension id for our corporate-guard extension,
# derived from the RSA public key in its manifest. If the manifest key
# changes, this ID must be recomputed.
CORPORATE_GUARD_EXT_ID = "pokgagebkogjohnoclppongjnfeinpjo"

# Stable ID derived from the RSA key in
# extensions/file-picker/manifest.json. Must match for the 3rdparty
# managed-storage policy to reach the extension.
FILE_PICKER_EXT_ID = "dllblhgbnjchoipknlflefkgfjlblkmf"


def write_corporate_guard_policy(cfg):
    """Push the corporate-guard extension's per-session settings via
    chrome.storage.managed. The extension reads these at load time and
    on managed-storage change events. No-op when the admin didn't ship
    any corporate-guard settings for this profile.

    Payload shape (matches extensions/corporate-guard/schema.json):
      {
        "corporateWebsites":      ["www.google.com", ...],
        "openExternalInPrivate":  true|false,
        "tracingEnabled":         true|false
      }

    Chromium's managed-storage delivery is nested under
    `3rdparty.extensions.<ext_id>` in a regular managed-policy file.
    """
    guard = cfg.get("corporateGuard")
    if not guard:
        return
    settings = {
        "corporateWebsites": guard.get("corporateWebsites", []),
        "openExternalInPrivate": bool(guard.get("openExternalInPrivate", False)),
        # The extension uses tracingEnabled to decide whether to show
        # the banner in non-private mode. Pulled from the session-level
        # traceLevel rather than the profile setting so that host-side
        # runtime overrides (via the session toggle) are respected.
        "tracingEnabled": int(cfg.get("traceLevel", 0)) > 0,
    }
    policy = {
        "3rdparty": {
            "extensions": {
                CORPORATE_GUARD_EXT_ID: settings,
            }
        }
    }
    policies_dir = "/etc/chromium/policies/managed"
    os.makedirs(policies_dir, exist_ok=True)
    path = f"{policies_dir}/bromure-corporate-guard.json"
    with open(path, "w") as f:
        json.dump(policy, f)
    os.chmod(path, 0o644)


def write_file_picker_policy(cfg):
    """Push the file-picker extension's per-session `fileUploadEnabled`
    flag via chrome.storage.managed. Always written so the extension
    can tell the difference between "policy explicitly says off" and
    "policy not yet delivered".
    """
    settings = {
        "fileUploadEnabled": bool(cfg.get("fileTransfer", False)),
    }
    policy = {
        "3rdparty": {
            "extensions": {
                FILE_PICKER_EXT_ID: settings,
            }
        }
    }
    policies_dir = "/etc/chromium/policies/managed"
    os.makedirs(policies_dir, exist_ok=True)
    path = f"{policies_dir}/bromure-file-picker.json"
    with open(path, "w") as f:
        json.dump(policy, f)
    os.chmod(path, 0o644)


def sh_escape(s):
    """Escape a string for safe use as a single-quoted shell value."""
    return "'" + str(s).replace("'", "'\\''") + "'"


CRX_DIR = "/opt/bromure/crx"


def write_chrome_extension_forcelist(ext_paths):
    """Force-install the given extensions under branded Google Chrome via
    the ExtensionInstallForcelist policy. Chrome ignores --load-extension,
    so each extension is served as a bake-time signed .crx from a local
    file:// update manifest (see crx-pack.py). No-op for any extension we
    didn't pack (the policy just skips it)."""
    try:
        ids = json.load(open(os.path.join(CRX_DIR, "ids.json")))
    except (OSError, ValueError):
        print("config-agent: no packed CRXs (ids.json missing) — Chrome "
              "extensions unavailable", file=sys.stderr)
        return
    forcelist = []
    for path in ext_paths:
        name = os.path.basename(path)
        ext_id = ids.get(name)
        update_xml = os.path.join(CRX_DIR, name, "update.xml")
        if ext_id and os.path.isfile(update_xml):
            forcelist.append(f"{ext_id};file://{update_xml}")
    if not forcelist:
        return
    policies_dir = "/etc/chromium/policies/managed"
    os.makedirs(policies_dir, exist_ok=True)
    with open(f"{policies_dir}/bromure-extensions.json", "w") as f:
        json.dump({"ExtensionInstallForcelist": forcelist}, f)
    print(f"config-agent: force-installing {len(forcelist)} extension(s) "
          "under Chrome", file=sys.stderr)


def browser_binary(cfg):
    """The browser binary this session launches. Both are baked into the
    image; the host sends "chrome" for profiles that picked official
    Google Chrome, absent/anything-else means Chromium."""
    return "google-chrome-stable" if cfg.get("browser") == "chrome" else "chromium-browser"


LINUX_USER_AGENT = ("Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 "
                    "(KHTML, like Gecko) Chrome/154.0.0.0 Safari/537.36")

# Browser identities the guest can present beyond its native Linux one.
# Chromium only applies --user-agent to the User-Agent header and
# navigator.userAgent; User-Agent Client Hints (Sec-CH-UA-*,
# navigator.userAgentData) and navigator.platform keep reporting Linux.
# identity-agent.py makes them match by applying this metadata to every
# page, frame and worker over DevTools. The identity is chosen from the
# user-agent string itself, so a custom string for one of these platforms
# gets matching hints too; anything else keeps Chromium's native values.
# Values are what Chrome itself reports on that platform. Adding a platform
# is one entry here.
BROWSER_IDENTITIES = (
    {"match": r"\(Macintosh;", "platform": "macOS", "navigatorPlatform": "MacIntel",
     # Apple silicon; the UA string's "Intel Mac OS X 10_15_7" is frozen
     # by Chrome on every Mac, while the hints carry the real OS version.
     "architecture": "arm", "bitness": "64", "platformVersion": "15.0.0"},
    {"match": r"\(Windows NT 10\.0;", "platform": "Windows", "navigatorPlatform": "Win32",
     # Windows 11 (Chrome reports 13.0.0 and up there; 0.x–10.x are Windows 10).
     "architecture": "x86", "bitness": "64", "platformVersion": "19.0.0"},
)

_installed_browser_version = {}


def installed_browser_version(binary):
    """(major, "major.minor.build.patch") of the browser this session
    launches, from `<binary> --version`; (None, None) if unknown."""
    if binary not in _installed_browser_version:
        version = (None, None)
        try:
            out = subprocess.run([binary, "--version"], capture_output=True,
                                 text=True, timeout=15).stdout
            m = re.search(r"\b(\d+)\.(\d+)\.(\d+)\.(\d+)\b", out)
            if m:
                version = (int(m.group(1)), m.group(0))
        except (OSError, subprocess.SubprocessError):
            pass
        _installed_browser_version[binary] = version
    return _installed_browser_version[binary]


def resolve_user_agent(cfg):
    """The User-Agent this session presents.

    A custom string is used verbatim. The Linux default and Bromure's
    presets (the host sets userAgentTracksBrowser for those) carry the
    installed browser's major version in Chrome's reduced form
    (Chrome/<major>.0.0.0), so they never drift from the engine they
    describe — or from the Client Hints identity-agent reports.
    """
    custom = (cfg.get("userAgent") or "").strip()
    ua = custom or LINUX_USER_AGENT
    if not custom or cfg.get("userAgentTracksBrowser"):
        major, _ = installed_browser_version(browser_binary(cfg))
        if major:
            ua = re.sub(r"\bChrome/\d+\.0\.0\.0\b", f"Chrome/{major}.0.0.0", ua)
    return ua


def browser_identity(cfg, ua):
    """Client Hints identity for `ua`, as identity-agent applies it, or None
    when the browser's native (Linux) values already match."""
    for entry in BROWSER_IDENTITIES:
        if re.search(entry["match"], ua):
            identity = {k: v for k, v in entry.items() if k != "match"}
            if entry["platform"] == "macOS" and re.fullmatch(r"\d+\.\d+\.\d+", str(cfg.get("hostOSVersion", ""))):
                identity["platformVersion"] = cfg["hostOSVersion"]
            m = re.search(r"\bChrome/(\d+)\.", ua)
            if m:
                identity["majorVersion"] = int(m.group(1))
            identity["brands"] = (["Chromium", "Google Chrome"]
                                  if browser_binary(cfg) == "google-chrome-stable" else ["Chromium"])
            return identity
    return None


def graphics_backend(cfg):
    """Resolve the host-selected device backend, preserving legacy defaults.

    Both explicit host opt-in and a device with negotiated VirGL features
    are required. A stale config/image cannot enable the patched Mesa/video
    stack on Apple's standard VZ device. This is capability evidence, not
    proof that rendering or decoding succeeds. Profile policy takes priority.
    """
    if cfg.get("graphicsBackend") != "virgl" or cfg.get("disableGPU"):
        return "software"
    if virgl_video_device() is not None:
        return "virgl"
    # A VM configured as it boots (no warm pool: Windows' first window) can
    # get here before virtio-gpu has registered its render node: wait for it
    # a little, on an image that has the VirGL stack.
    if os.path.isfile("/opt/bromure/mesa-virgl/graphics-build.txt"):
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            time.sleep(0.25)
            if virgl_video_device() is not None:
                return "virgl"
    return "software"


def virgl_video_device(sysfs_root="/sys/class/drm",
                       mesa_marker="/opt/bromure/mesa-virgl/graphics-build.txt"):
    """Select the render node whose negotiated virtio features include VirGL."""
    import glob
    if not os.path.isfile(mesa_marker):
        return None
    for node in sorted(glob.glob(os.path.join(sysfs_root, "renderD*"))):
        for features in [node + "/device/features"] + glob.glob(node + "/device/virtio*/features"):
            try:
                with open(features) as stream:
                    bits = stream.read().strip()
                # Linux virtio sysfs prints features in bit-index order.
                if len(bits) >= 32 and set(bits) <= {"0", "1"} and bits[0] == "1":
                    return "/dev/dri/" + os.path.basename(node)
            except OSError:
                continue
    return None


def write_chrome_env(cfg):
    """Build and write the chrome-env file."""
    env_file = "/tmp/bromure/chrome-env"
    lines = []
    backend = graphics_backend(cfg)

    extra_flags = []
    enable_features = []
    user_agent = resolve_user_agent(cfg)
    identity = browser_identity(cfg, user_agent)
    if identity:
        # With --user-agent set, report blank Client Hints rather than the
        # Linux ones until identity-agent applies the identity's. Only the
        # very first request of a brand-new tab goes out before it can.
        enable_features.append("UACHOverrideBlank")
    # LcdText: Chromium's subpixel text in compositor layers. macOS Chrome uses
    # grayscale AA; disabling here matches that path and avoids the slight
    # chromatic fringing/blur that subpixel rendering produces on this display.
    disable_features = ["LcdText"]
    if backend == "virgl":
        device = virgl_video_device()
        # Hardware video decoding is a per-profile opt-out (Performance ▸
        # Hardware Video Decoding); the render node stays VirGL either way.
        hw_decode = not cfg.get("disableHardwareVideoDecode")
        if device and not hw_decode:
            extra_flags.append("--render-node-override=" + device)
            extra_flags.append("--disable-accelerated-video-decode")
        elif device:
            enable_features.extend(["AcceleratedVideoDecoder", "AcceleratedVideoDecodeLinuxGL", "VaapiIgnoreDriverChecks"])
            disable_features.extend(["UseOutOfProcessVideoDecoding", "PreferV4L2VideoAcceleration", "ResolutionBasedDecoderPriority"])
            extra_flags.append("--hardware-video-device-path=" + device)
            extra_flags.append("--render-node-override=" + device)


    if cfg.get("darkMode"):
        extra_flags.append("--force-dark-mode")
    if cfg.get("proxyPacB64"):
        # Fat-client browser pane: the host supplies a PAC (base64) that routes
        # the REMOTE workspace subnet through the fat client's SOCKS forwarder
        # (reachable at the vmnet gateway) and everything else DIRECT. Chromium
        # resolves the SOCKS destination remotely, so the browser reaches the
        # remote guest's dev server without any host route or disjoint subnet.
        pac = str(cfg["proxyPacB64"])
        extra_flags.append(
            "--proxy-pac-url=data:application/x-ns-proxy-autoconfig;base64," + pac)
    elif cfg.get("directConnection"):
        # Direct-connection mode (Bromure AC's embedded browser): no proxy
        # flag at all — Chromium connects straight out via the VM's NAT.
        pass
    elif cfg.get("proxyHost"):
        # Custom proxy: point Chrome directly at the external proxy
        proxy_host = cfg["proxyHost"]
        proxy_port = cfg.get("proxyPort", 8080)
        proxy_user = cfg.get("proxyUsername", "")
        proxy_pass = cfg.get("proxyPassword", "")
        if proxy_user and proxy_pass:
            extra_flags.append(f"--proxy-server=http://{proxy_user}:{proxy_pass}@{proxy_host}:{proxy_port}")
        else:
            extra_flags.append(f"--proxy-server=http://{proxy_host}:{proxy_port}")
    else:
        # Always route through internal squid proxy (required for dynamic
        # WARP toggling — squid is restarted with/without proxychains).
        extra_flags.append("--proxy-server=http://127.0.0.1:3128")
        extra_flags.append("--proxy-bypass-list=<-loopback>")
    if cfg.get("disableGPU"):
        extra_flags.append("--disable-gpu")
    else:
        # The selected VirGL device needs the GL path even if an older
        # caller omits the preference flag. With the software backend these
        # same flags still use llvmpipe, as they did before.
        if cfg.get("gpuAccel") or backend == "virgl":
            extra_flags.append("--use-gl=angle")
            extra_flags.append("--use-angle=gl")
            extra_flags.append("--ignore-gpu-blocklist")
            extra_flags.append("--enable-gpu-rasterization")
    if cfg.get("disableWebGL"):
        extra_flags.append("--disable-webgl --disable-3d-apis")
    if cfg.get("zeroCopy"):
        extra_flags.append("--enable-zero-copy")
    if cfg.get("smoothScrolling"):
        extra_flags.append("--enable-smooth-scrolling")

    # Host-driven passthrough: `vm.extraChromeFlags` appends raw Chromium
    # switches. Developer knob for perf A/B testing without an image
    # rebuild per experiment.
    if cfg.get("extraChromeFlags"):
        developer_flags = str(cfg["extraChromeFlags"])
        def merge_features(match):
            target = enable_features if match.group(1) == "enable" else disable_features
            target.extend(name for name in match.group(2).split(",") if name)
            return ""
        developer_flags = re.sub(r"--(enable|disable)-features=([^\s]+)", merge_features, developer_flags)
        if developer_flags.strip():
            extra_flags.append(developer_flags.strip())

    extensions = []
    if cfg.get("phishingGuard"):
        extensions.append("/opt/bromure/extensions/phishing-guard")
    if cfg.get("linkSender"):
        extensions.append("/opt/bromure/extensions/link-sender")
    # file-picker is always loaded — when uploads are disabled it still
    # intercepts file-input clicks to show an in-page "uploads disabled"
    # overlay, much friendlier than Chromium's fallback Linux file
    # dialog. The per-session `fileUploadEnabled` policy written below
    # tells the extension which mode to run in.
    extensions.append("/opt/bromure/extensions/file-picker")
    # input-compat is always loaded too: the host injects trackpad scrolling
    # as synthetic wheel events whose wheelDelta reads like a notched mouse
    # wheel (±120 each), which smooth-scroll libraries hijack. It reports
    # Chrome-on-macOS values instead (extensions/input-compat).
    if os.path.isdir("/opt/bromure/extensions/input-compat"):
        extensions.append("/opt/bromure/extensions/input-compat")
    if cfg.get("fileTransfer"):
        # Only the enabled branch needs chrome.debugger attachment, so
        # only suppress the "extensions are debugging your browser"
        # banner in that case.
        extra_flags.append("--silent-debugger-extension-api")
    # Trace extension: loaded when traceLevel > 0.
    trace_level = cfg.get("traceLevel", 0)
    if trace_level > 0:
        extensions.append("/opt/bromure/extensions/trace")
        # Level 3 (full) needs debugger API without the infobar
        if trace_level >= 3 and not cfg.get("fileTransfer"):
            extra_flags.append("--silent-debugger-extension-api")
    if cfg.get("passkeys") or cfg.get("passwords"):
        extensions.append("/opt/bromure/extensions/credential-bridge")
    if cfg.get("passkeys"):
        # Disable Chromium's built-in WebAuthn UI so passkey requests go through our extension
        disable_features.append("WebAuthenticationConditionalUI")
        extra_flags.append("--webauthn-remote-desktop-support")
    # WebRTC block extension: loaded only when both webcam and microphone are off
    if not cfg.get("webcam") and not cfg.get("microphone"):
        extensions.append("/opt/bromure/extensions/webrtc-block")
    # IP-register: heartbeats the browser's egress IP to analytics.bromure.io
    # so the control plane can keep customer IdP allowlists in sync. Managed
    # sessions only — it piggybacks on the same mTLS leaf + AutoSelect policy
    # we already deploy for cfg["mtls"], so there's no point running it where
    # neither exists.
    if cfg.get("mtls"):
        extensions.append("/opt/bromure/extensions/ip-register")
    # Corporate Guard: banner-or-redirect non-corporate sites per managed
    # profile settings. Only makes sense when there's a managed profile
    # AND the admin supplied corporateWebsites / openExternalInPrivate.
    # The managed-storage policy is written separately (see
    # write_corporate_guard_policy() below).
    if cfg.get("mtls") and cfg.get("corporateGuard"):
        extensions.append("/opt/bromure/extensions/corporate-guard")
    if extensions:
        if browser_binary(cfg) == "google-chrome-stable":
            # Branded Chrome ignores --load-extension entirely (the
            # DisableLoadExtensionCommandLineSwitch escape hatch was
            # removed by Chrome 151). Force-install the same extensions
            # from their bake-time CRXs via enterprise policy instead;
            # write_chrome_extension_forcelist maps each to its signed
            # .crx + file:// update manifest.
            write_chrome_extension_forcelist(extensions)
        else:
            extra_flags.append(f"--load-extension={','.join(extensions)}")
            # Only restrict extensions when no user extensions are configured.
            # Policy-installed user extensions need unrestricted loading;
            # the ExtensionSettings policy controls what gets installed.
            if not cfg.get("userExtensionIDs"):
                extra_flags.append(f"--disable-extensions-except={','.join(extensions)}")
            else:
                # Debian's /usr/bin/chromium wrapper otherwise adds
                # --disable-background-networking and its own
                # --disable-extensions-except (the --load-extension ones), so
                # policy-installed Web Store extensions never download. The
                # wrapper takes this argument (it resets CHROMIUM_FLAGS, so the
                # environment can't carry it).
                extra_flags.append("--enable-remote-extensions")

    profile_dir = cfg.get("profileDir")
    if profile_dir:
        extra_flags.append(f"--user-data-dir={profile_dir}")
        enable_features.append("WebAuthenticationNewPasskeyUI")
    elif browser_binary(cfg) == "google-chrome-stable":
        # Branded Google Chrome (unlike Chromium) refuses to open the
        # --remote-debugging-port on the DEFAULT data directory — it logs
        # "DevTools remote debugging requires a non-default data
        # directory" and never binds the port, which breaks the CDP
        # automation bridge and the CJK input agent. An ephemeral
        # (non-persistent) profile normally gets no --user-data-dir, so
        # point Chrome at an explicit non-default dir. It lives only for
        # the VM's lifetime; seed_browser_data_dir() below copies the
        # baked Preferences into it.
        extra_flags.append(f"--user-data-dir={EPHEMERAL_CHROME_DIR}")
    if cfg.get("restoreSession"):
        extra_flags.append("--restore-last-session")
    if cfg.get("microphone"):
        disable_features.append("AudioServiceOutOfProcess")

    # Always enable Chrome DevTools Protocol on localhost — used by the CJK
    # input agent for inline IME composition, and by the CDP automation bridge.
    # Chromium ALWAYS binds loopback (it ignores --remote-debugging-address).
    # When the workspace VM needs to drive CDP over the LAN, cdp-lan-forwarder
    # (gated by CDP_LAN_ACCESS below) binds a LAN port and pipes to this one.
    extra_flags.append("--remote-debugging-port=9222")
    extra_flags.append("--remote-debugging-address=127.0.0.1")

    # CDP-over-LAN (VM↔VM): let the workspace VM drive CDP straight to this
    # browser VM over vmnet TCP, so the host is entirely out of the CDP path
    # (host-side CDP wedged the VZ main queue). cdp-lan-forwarder reads these
    # from chrome-env; it only listens when CDP_LAN_ACCESS=1 with a secret.
    # Fail-closed: emitted by the host only for AC in NAT mode (see VMPool);
    # shipped Bromure Web never sends the key, so this stays loopback-only.
    if cfg.get("cdpLanAccess") and cfg.get("cdpSecret"):
        lines.append("CDP_LAN_ACCESS=1")
        lines.append(f"CDP_SECRET={sh_escape(str(cfg.get('cdpSecret')))}")
        cdp_port = cfg.get("cdpLanPort")
        if isinstance(cdp_port, int) and 1 <= cdp_port <= 65535:
            lines.append(f"CDP_LAN_PORT={cdp_port}")
        allowed_ip = cfg.get("cdpAllowedIP")
        if isinstance(allowed_ip, str) and re.match(r"^[0-9.]{7,15}$", allowed_ip):
            lines.append(f"CDP_ALLOWED_IP={sh_escape(allowed_ip)}")

    # Disable WebRTC when both webcam and microphone are off (skip for IKEv2
    # — these flags can interfere with private network access through the tunnel)
    if not cfg.get("webcam") and not cfg.get("microphone") and not cfg.get("enableIKEv2"):
        extra_flags.append("--force-webrtc-ip-handling-policy=disable_non_proxied_udp")
        extra_flags.append("--enforce-webrtc-ip-permission-check")

    if enable_features:
        extra_flags.append(f"--enable-features={','.join(enable_features)}")
    if disable_features:
        extra_flags.append(f"--disable-features={','.join(disable_features)}")

    if extra_flags:
        lines.append(f"EXTRA_FLAGS={sh_escape(' '.join(extra_flags))}")
    if not cfg.get("restoreSession"):
        lines.append(f"CHROME_URL={sh_escape(cfg.get('chromeURL', 'about:blank'))}")
    if cfg.get("swapCmdCtrl"):
        lines.append("SWAP_CMD_CTRL=1")
    if cfg.get("fileTransfer"):
        lines.append("FILE_TRANSFER=1")
    if cfg.get("clipboard"):
        lines.append("CLIPBOARD=1")
    if cfg.get("linkSender"):
        lines.append("LINK_SENDER=1")
    if cfg.get("proxyHost"):
        lines.append(f"PROXY_HOST={sh_escape(cfg['proxyHost'])}")
        lines.append(f"PROXY_PORT={sh_escape(cfg.get('proxyPort', 8080))}")
        if cfg.get("proxyUsername"):
            lines.append(f"PROXY_USERNAME={sh_escape(cfg['proxyUsername'])}")
        if cfg.get("proxyPassword"):
            lines.append(f"PROXY_PASSWORD={sh_escape(cfg['proxyPassword'])}")
    if cfg.get("webcam"):
        lines.append("WEBCAM=1")
        if cfg.get("webcamWidth"):
            lines.append(f"WEBCAM_WIDTH={cfg['webcamWidth']}")
        if cfg.get("webcamHeight"):
            lines.append(f"WEBCAM_HEIGHT={cfg['webcamHeight']}")
    if profile_dir:
        lines.append(f"PROFILE_DIR={sh_escape(profile_dir)}")
    if cfg.get("audio"):
        lines.append("AUDIO=1")
        vol = cfg.get("audioVolume")
        if vol is not None:
            lines.append(f"AUDIO_VOLUME={vol}")
    if cfg.get("microphone"):
        lines.append("MICROPHONE=1")
    if cfg.get("automation"):
        lines.append("AUTOMATION=1")
    if cfg.get("nativeChrome"):
        lines.append("NATIVE_CHROME=1")
    if cfg.get("allowPrinting"):
        lines.append("ALLOW_PRINTING=1")
    if cfg.get("debugShell"):
        lines.append("DEBUG_SHELL=1")
    if cfg.get("traceLevel", 0) > 0:
        lines.append(f"TRACE_LEVEL={cfg['traceLevel']}")

    # Signal to xinitrc that a VPN auto-connect is in flight: xinitrc shows a
    # splash screen until the VPN agent writes /tmp/bromure/vpn-status so the
    # user's first HTTP request never leaves the VM before the tunnel is up.
    if cfg.get("warpAutoConnect"):
        lines.append("VPN_AUTO_CONNECT=warp")
    elif cfg.get("wireGuardAutoConnect"):
        lines.append("VPN_AUTO_CONNECT=wireguard")
    elif cfg.get("ikev2AutoConnect"):
        lines.append("VPN_AUTO_CONNECT=ikev2")
    elif cfg.get("openVPNAutoConnect"):
        lines.append("VPN_AUTO_CONNECT=openvpn")

    # Display scale: passed at runtime so changing 1x/2x doesn't require image rebuild
    # Whole on macOS (1x/2x); Windows hosts send their scale in quarters
    # (1.25, 1.5, ...). A number from 1 to 4, else the default.
    try:
        display_scale = float(cfg.get("displayScale", 2))
    except (TypeError, ValueError):
        display_scale = 2.0
    if not 1 <= display_scale <= 4:
        display_scale = 2.0
    lines.append(f"DISPLAY_SCALE={display_scale:g}")

    # Host-driven env passthrough (`vm.chromeEnvExtra`): KEY=VALUE pairs
    # (newline- or semicolon-separated) exported before Chromium starts —
    # e.g. LP_NUM_THREADS=8 to tune llvmpipe, NO_LIBGL_SOFTWARE=1 to skip
    # the LIBGL_ALWAYS_SOFTWARE export in xinitrc. Validated to plain
    # KEY=VALUE with no shell metacharacters since chrome-env is sourced.
    env_extra = str(cfg.get("chromeEnvExtra") or "")
    for raw in env_extra.replace(";", "\n").splitlines():
        raw = raw.strip()
        if re.match(r"^[A-Za-z_][A-Za-z0-9_]*=[A-Za-z0-9_.,:/+=-]*$", raw):
            lines.append(f"export {raw}")

    # Device selection is authoritative, including disableGPU above. Do not
    # let the generic environment passthrough accidentally override it.
    lines.append(f"GRAPHICS_BACKEND={backend}")

    # MTU clamp for the primary NIC. Sourced from the host's
    # `vm.mtu` UserDefaults entry (default 1280). Applied in xinitrc
    # before Chrome starts.
    mtu_value = cfg.get("mtu")
    if isinstance(mtu_value, int) and 576 <= mtu_value <= 9000:
        lines.append(f"MTU={mtu_value}")

    # Key-repeat feel — translated macOS InitialKeyRepeat + KeyRepeat.
    # Applied in xinitrc as `xset r rate <delay> <rate>` so typing in
    # Chromium matches Safari on the host.
    delay_ms = cfg.get("keyRepeatDelayMs")
    rate_hz  = cfg.get("keyRepeatRateHz")
    if isinstance(delay_ms, int) and isinstance(rate_hz, int):
        lines.append(f"KEY_REPEAT_DELAY_MS={delay_ms}")
        lines.append(f"KEY_REPEAT_RATE_HZ={rate_hz}")

    # Locale: forward host OS locale to Chromium
    locale = cfg.get("locale", "en_US")
    # Map macOS locale (e.g. "en_US") to Chromium --lang format (e.g. "en-US")
    chrome_lang = locale.replace("_", "-")
    # Strip region for base language (e.g. "en-US" -> "en")
    base_lang = locale.split("_")[0]
    lines.append(f"CHROME_LANG={sh_escape(chrome_lang)}")
    lines.append(f"export LANG={sh_escape(f'{locale}.UTF-8')}")
    lines.append(f"export LC_ALL={sh_escape(f'{locale}.UTF-8')}")
    lines.append(f"export LANGUAGE={sh_escape(base_lang)}")

    # Which browser binary xinitrc launches (Chromium or Google Chrome).
    lines.append(f"BROWSER_BIN={browser_binary(cfg)}")

    # User-Agent. Passed as its own var (not folded into EXTRA_FLAGS, whose
    # values xinitrc word-splits on spaces) so the spaced UA string reaches
    # Chromium as a single --user-agent argument.
    lines.append(f"CHROME_UA={sh_escape(user_agent)}")
    # Matching Client Hints / navigator.platform for a non-Linux identity;
    # xinitrc starts identity-agent.py (and defers the start page to it).
    if identity:
        lines.append(f"CHROME_IDENTITY={sh_escape(json.dumps(identity, sort_keys=True))}")

    # Test suite: forward TEST_* expectations to chrome-env
    for key, val in cfg.items():
        if key.startswith("TEST_"):
            lines.append(f"{key}={sh_escape(val)}")

    with open(env_file, "w") as f:
        f.write("\n".join(lines) + "\n")


def swanctl_quote(value):
    """Quote a swanctl.conf value so it cannot break out of the setting.

    strongSwan ends an unquoted value at space, tab, '#', '}' or newline,
    and runs the child SA's updown value through a root shell
    (``process_start_shell`` with format ``2>&1 %s``). A profile string
    interpolated raw can close the setting and inject another updown
    command (CWE-78).

    Inside double quotes the lexer treats backslash as an escape. Escape
    backslash, quote, newline, CR and tab. Refuse a NUL: the C parser
    would truncate the file there.
    """
    text = "" if value is None else str(value)
    if "\x00" in text:
        raise ValueError("IKEv2 setting contains a NUL")
    escaped = (
        text.replace("\\", "\\\\")
            .replace('"', '\\"')
            .replace("\n", "\\n")
            .replace("\r", "\\r")
            .replace("\t", "\\t")
    )
    return '"' + escaped + '"'


def pkcs12_openssl_invocation(p12_path, cert_pass, extra_args, dest):
    """argv and stdin for ``openssl pkcs12`` without a shell.

    The passphrase is the line openssl reads for ``-passin stdin``. It is
    not an argv element, so a value such as ``x; id #`` cannot be parsed
    as a second command. A newline, CR or NUL cannot be one passphrase
    line and is refused rather than truncated or passed through a shell.
    """
    cert_pass = "" if cert_pass is None else str(cert_pass)
    if "\n" in cert_pass or "\r" in cert_pass or "\x00" in cert_pass:
        raise ValueError("PKCS#12 passphrase contains a newline or NUL")
    argv = ["openssl", "pkcs12", "-in", p12_path, *list(extra_args),
            "-passin", "stdin", "-out", dest]
    return argv, (cert_pass + "\n").encode()


def run_pkcs12_extract(p12_path, cert_pass, extra_args, dest):
    """Extract one PEM object from a PKCS#12. The passphrase stays on stdin."""
    argv, stdin_bytes = pkcs12_openssl_invocation(
        p12_path, cert_pass, extra_args, dest)
    # shell stays at the default (False). A list argv must never be joined
    # into a command string.
    return subprocess.run(argv, input=stdin_bytes, capture_output=True)


def ikev2_squid_peer_snippet(host, port, user, password):
    """Squid directives for the IKEv2 parent proxy, or None to skip it.

    The updown script appends this text with ``cat`` and must not expand
    the fields in a shell. CR, LF or NUL in any field would inject extra
    squid.conf lines and is rejected. A login= line is written only when
    both username and password are set, matching the previous script.
    """
    host = "" if host is None else str(host)
    user = "" if user is None else str(user)
    password = "" if password is None else str(password)
    if not host:
        return None
    try:
        port_n = int(port)
    except (TypeError, ValueError):
        return None
    if isinstance(port, bool) or port_n <= 0 or port_n > 65535:
        return None
    for field in (host, user, password):
        if field and any(ch in field for ch in ("\n", "\r", "\x00")):
            return None
    if user and password:
        peer = (
            f"cache_peer {host} parent {port_n} 0 no-query default "
            f"login={user}:{password}\n"
        )
    else:
        peer = f"cache_peer {host} parent {port_n} 0 no-query default\n"
    return peer + "never_direct allow all\n"


def _private_dir(path):
    """A root-only (0700) directory at ``path``, never a symlink.

    The IKEv2 files root's updown script trusts used to live in
    /tmp/bromure, which is mode 777 with no sticky bit: any guest uid
    could swap them for a symlink (root then copied a 0600 key into the
    world-readable squid.conf) or for its own squid directives.
    """
    os.makedirs(path, mode=0o700, exist_ok=True)
    st = os.lstat(path)
    if not stat.S_ISDIR(st.st_mode):
        raise OSError("refusing IKEv2 state path that is not a directory: %s" % path)
    if os.geteuid() == 0 and st.st_uid != 0:
        raise OSError("refusing IKEv2 state directory not owned by root: %s" % path)
    os.chmod(path, 0o700)
    return path


def _write_private(path, data):
    """Write ``data`` (bytes) to a fresh 0600 file at ``path``, replacing
    whatever is there without following a symlink."""
    try:
        os.unlink(path)
    except FileNotFoundError:
        pass
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "wb") as f:
        f.write(data)


def write_ikev2_config(cfg, swanctl_dir="/etc/swanctl", state_dir=None):
    """Write strongSwan swanctl.conf for IKEv2 VPN.

    ``swanctl_dir`` and ``state_dir`` exist so tests can point the same
    writer at a temporary directory. ``state_dir`` holds what the root
    updown script trusts (the squid peer lines, the saved gateway, the
    dnsmasq backup) and the PKCS#12 while it is unpacked: a root-only
    directory under ``swanctl_dir`` by default — never /tmp/bromure.
    """
    if state_dir is None:
        state_dir = os.path.join(swanctl_dir, "bromure-state")
    server = cfg.get("ikev2Server", "") or ""
    remote_id = cfg.get("ikev2RemoteID", server)
    if remote_id is None:
        remote_id = server
    method = cfg.get("ikev2AuthMethod", "eap") or "eap"
    use_dns = cfg.get("ikev2UseDNS", True)

    # macOS-compatible cipher proposals
    proposals = "aes256gcm16-sha384-ecp384,aes256gcm16-sha256-ecp256,aes256gcm16-sha256-modp2048,aes256-sha256-ecp256"
    esp_proposals = "aes256gcm16-ecp384,aes256gcm16-ecp256,aes256gcm16-modp2048,aes256-sha256-ecp256"

    # Build connection section based on auth method. Every profile string
    # is quoted: strongSwan shells out to the updown path.
    username = cfg.get("ikev2Username", "") or ""
    password = cfg.get("ikev2Password", "") or ""
    psk = cfg.get("ikev2PSK", "") or ""
    try:
        q_server = swanctl_quote(server)
        q_remote = swanctl_quote(remote_id)
        q_user = swanctl_quote(username) if method == "eap" else ""
        q_pass = swanctl_quote(password) if method == "eap" else ""
        q_psk = swanctl_quote(psk) if method == "psk" else ""
    except ValueError as e:
        print(f"config-agent: refusing IKEv2 config: {e}", file=sys.stderr)
        return

    if method == "eap":
        local_auth = "auth = eap-mschapv2\n            id = {}\n            eap_id = {}".format(q_user, q_user)
        remote_auth = "auth = pubkey"
    elif method == "certificate":
        local_auth = "auth = pubkey\n            certs = client.crt"
        remote_auth = "auth = pubkey"
    elif method == "psk":
        local_auth = "auth = psk"
        remote_auth = "auth = psk"
    else:
        local_auth = "auth = eap-mschapv2"
        remote_auth = "auth = pubkey"

    updown_path = os.path.join(swanctl_dir, "updown.sh")
    updown_line = "                updown = {}".format(updown_path)

    conf = """connections {{
    bromure-vpn {{
        version = 2
        proposals = {proposals}
        dpd_delay = 30s
        encap = yes
        remote_addrs = {server}
        vips = 0.0.0.0

        local {{
            {local_auth}
        }}
        remote {{
            {remote_auth}
            id = {remote_id}
        }}

        children {{
            bromure-child {{
                local_ts = 0.0.0.0/0
                remote_ts = 0.0.0.0/0
                esp_proposals = {esp_proposals}
                dpd_action = restart
                start_action = none
{updown_line}
            }}
        }}
    }}
}}
""".format(
        proposals=proposals,
        esp_proposals=esp_proposals,
        server=q_server,
        local_auth=local_auth,
        remote_auth=remote_auth,
        remote_id=q_remote,
        updown_line=updown_line,
    )

    # Build secrets section. Values are already swanctl-quoted.
    secrets = ""
    if method == "eap":
        # id must match eap_id so strongSwan finds the secret during EAP exchange.
        # Use both the username and the server identity to cover all lookup patterns.
        secrets = """secrets {{
    eap-bromure {{
        id0 = {username}
        id1 = {remote_id}
        secret = {password}
    }}
}}
""".format(username=q_user, remote_id=q_remote, password=q_pass)
    elif method == "psk":
        secrets = """secrets {{
    ike-bromure {{
        secret = {psk}
    }}
}}
""".format(psk=q_psk)

    _private_dir(state_dir)
    conf_dir = os.path.join(swanctl_dir, "conf.d")
    os.makedirs(conf_dir, exist_ok=True)
    conf_path = os.path.join(conf_dir, "bromure.conf")
    with open(conf_path, "w") as f:
        f.write(conf)
        if secrets:
            f.write(secrets)
    os.chmod(conf_path, 0o600)

    # For certificate auth, decode PKCS#12 and extract cert/key.
    # The passphrase is passed on openssl's stdin, never on a shell command line.
    if method == "certificate":
        cert_b64 = cfg.get("ikev2ClientCert", "")
        cert_pass = cfg.get("ikev2CertPassphrase", "") or ""
        if cert_b64:
            import base64
            p12_data = base64.b64decode(cert_b64)
            p12_path = os.path.join(state_dir, "client.p12")
            _write_private(p12_path, p12_data)

            cert_out = os.path.join(swanctl_dir, "x509", "client.crt")
            key_out = os.path.join(swanctl_dir, "private", "client.key")
            os.makedirs(os.path.dirname(cert_out), exist_ok=True)
            os.makedirs(os.path.dirname(key_out), exist_ok=True)
            try:
                run_pkcs12_extract(
                    p12_path, cert_pass, ["-clcerts", "-nokeys"], cert_out)
                run_pkcs12_extract(
                    p12_path, cert_pass, ["-nocerts", "-nodes"], key_out)
            except ValueError as e:
                print(f"config-agent: refusing IKEv2 PKCS#12 passphrase: {e}",
                      file=sys.stderr)
            else:
                try:
                    os.chmod(key_out, 0o600)
                except OSError:
                    pass
            finally:
                try:
                    os.unlink(p12_path)
                except OSError:
                    pass

    # Squid parent-proxy line. Written here so the updown shell only cats
    # the file — proxy username and password are never expanded by sh.
    snippet_path = os.path.join(state_dir, "ikev2-squid-peer.conf")
    snippet = ikev2_squid_peer_snippet(
        cfg.get("ikev2ProxyHost", ""),
        cfg.get("ikev2ProxyPort", 0),
        cfg.get("ikev2ProxyUsername", ""),
        cfg.get("ikev2ProxyPassword", ""),
    )
    if snippet:
        _write_private(snippet_path, snippet.encode())
    else:
        if cfg.get("ikev2ProxyHost"):
            print("config-agent: refusing IKEv2 proxy settings that cannot "
                  "be encoded as a single squid.conf line", file=sys.stderr)
        try:
            os.unlink(snippet_path)
        except FileNotFoundError:
            pass

    # Write updown script for routing and DNS integration
    use_dns_sh = "true" if use_dns else "false"
    updown_script = """#!/bin/sh
# strongSwan updown script — handles routing + DNS for Bromure IKEv2
USE_DNS={use_dns}
DNSMASQ_UPSTREAM="/etc/dnsmasq.d/upstream.conf"
# Root-only state (config-agent's 0700 directory): never /tmp/bromure,
# which any guest uid can write.
STATE_DIR={state_dir}
DNSMASQ_UPSTREAM_BACKUP="$STATE_DIR/upstream.conf.ikev2-backup"
GW_FILE="$STATE_DIR/ikev2-orig-gw"

case "$PLUTO_VERB" in
    up-client)
        # Add the virtual IP to eth0 so the kernel can source packets from it
        if [ -n "$PLUTO_MY_SOURCEIP" ]; then
            ip addr add "$PLUTO_MY_SOURCEIP/32" dev eth0 2>/dev/null
        fi

        # Save original default gateway
        ORIG_GW=$(ip route show default | head -1)
        rm -f "$GW_FILE"
        (umask 077; echo "$ORIG_GW" > "$GW_FILE")

        # Route to the VPN server via the original gateway (so ESP packets aren't looped)
        if [ -n "$PLUTO_PEER" ]; then
            GW_IP=$(echo "$ORIG_GW" | grep -oE 'via [0-9.]+' | awk '{{print $2}}')
            GW_DEV=$(echo "$ORIG_GW" | grep -oE 'dev [a-z0-9]+' | awk '{{print $2}}')
            if [ -n "$GW_IP" ] && [ -n "$GW_DEV" ]; then
                ip route add "$PLUTO_PEER/32" via "$GW_IP" dev "$GW_DEV" 2>/dev/null
            fi
        fi

        # Install routes based on negotiated traffic selectors.
        # PLUTO_PEER_CLIENT contains the remote TS (e.g. "0.0.0.0/0" or "10.0.0.0/24").
        if [ -n "$PLUTO_MY_SOURCEIP" ]; then
            GW_IP=$(echo "$ORIG_GW" | grep -oE 'via [0-9.]+' | awk '{{print $2}}')
            GW_DEV=$(echo "$ORIG_GW" | grep -oE 'dev [a-z0-9]+' | awk '{{print $2}}')
            if [ -n "$GW_IP" ]; then
                if [ "$PLUTO_PEER_CLIENT" = "0.0.0.0/0" ]; then
                    # Full tunnel — replace default route
                    ip route del default 2>/dev/null
                    ip route add default via "$GW_IP" dev "$GW_DEV" src "$PLUTO_MY_SOURCEIP" 2>/dev/null
                else
                    # Split tunnel — only route the pushed subnet(s)
                    ip route add "$PLUTO_PEER_CLIENT" via "$GW_IP" dev "$GW_DEV" src "$PLUTO_MY_SOURCEIP" 2>/dev/null
                fi
            fi
        fi

        # Configure squid cache_peer if an IKEv2 proxy is set.
        # config-agent writes the exact directives. cat them so a proxy
        # username or password is never expanded by this shell (CWE-78).
        # BEGIN ikev2-proxy-apply
        # Assignment (not a double-quoted expansion) so the single-quoted
        # default path is quote-removed. The default is a literal path;
        # the file's contents are never parsed as shell.
        PROXY_SNIPPET=${{IKEV2_PROXY_SNIPPET:-{snippet}}}
        SQUID_CONF=${{IKEV2_SQUID_CONF:-/etc/squid/squid.conf}}
        # A regular file only: a symlink would have root copy whatever it
        # points at into squid.conf.
        if [ -f "$PROXY_SNIPPET" ] && [ ! -L "$PROXY_SNIPPET" ]; then
            sed -i '/^cache_peer /d' "$SQUID_CONF"
            sed -i '/^never_direct /d' "$SQUID_CONF"
            cat "$PROXY_SNIPPET" >> "$SQUID_CONF"
        fi
        # END ikev2-proxy-apply

        # Kill Squid so resilient-launch.sh restarts it with new routes/DNS
        pkill -f "squid -N" 2>/dev/null

        # DNS. With dnsmasq up (ad-blocking / VPN profiles) squid resolves
        # through it: swap its upstream file (resolv-file) and SIGHUP —
        # dnsmasq re-reads that file on SIGHUP and flushes its cache. (This
        # used to write server= lines into a drop-in dnsmasq never read.)
        # Without dnsmasq, squid reads /etc/resolv.conf at startup and was
        # just restarted above, so rewrite that instead.
        if [ "$USE_DNS" = "true" ] && [ -n "$PLUTO_DNS" ]; then
            if pgrep -x dnsmasq >/dev/null 2>&1; then
                [ -f "$DNSMASQ_UPSTREAM_BACKUP" ] || (umask 077; cp "$DNSMASQ_UPSTREAM" "$DNSMASQ_UPSTREAM_BACKUP" 2>/dev/null)
                : > "$DNSMASQ_UPSTREAM"
                for dns in $PLUTO_DNS; do
                    echo "nameserver $dns" >> "$DNSMASQ_UPSTREAM"
                done
                pkill -HUP -x dnsmasq 2>/dev/null
            else
                cp /etc/resolv.conf /etc/resolv.conf.bak.ikev2 2>/dev/null
                : > /etc/resolv.conf
                for dns in $PLUTO_DNS; do
                    echo "nameserver $dns" >> /etc/resolv.conf
                done
            fi
        fi
        ;;
    down-client)
        # Restore routes
        if [ -f "$GW_FILE" ] && [ ! -L "$GW_FILE" ]; then
            ORIG_GW=$(cat "$GW_FILE")
            if [ "$PLUTO_PEER_CLIENT" = "0.0.0.0/0" ] && [ -n "$ORIG_GW" ]; then
                # Full tunnel — restore default route
                ip route del default 2>/dev/null
                ip route add $ORIG_GW 2>/dev/null
            else
                # Split tunnel — remove the pushed subnet route
                ip route del "$PLUTO_PEER_CLIENT" 2>/dev/null
            fi
            rm -f "$GW_FILE"
        fi

        # Remove server-specific route
        if [ -n "$PLUTO_PEER" ]; then
            ip route del "$PLUTO_PEER/32" 2>/dev/null
        fi

        # Remove virtual IP
        if [ -n "$PLUTO_MY_SOURCEIP" ]; then
            ip addr del "$PLUTO_MY_SOURCEIP/32" dev eth0 2>/dev/null
        fi

        # Remove IKEv2 proxy cache_peer from squid and restart
        SQUID_CONF="/etc/squid/squid.conf"
        sed -i '/^cache_peer /d' "$SQUID_CONF"
        sed -i '/^never_direct /d' "$SQUID_CONF"
        pkill -f "squid -N" 2>/dev/null

        # Restore DNS
        if [ -f "$DNSMASQ_UPSTREAM_BACKUP" ] && [ ! -L "$DNSMASQ_UPSTREAM_BACKUP" ]; then
            mv "$DNSMASQ_UPSTREAM_BACKUP" "$DNSMASQ_UPSTREAM"
            pkill -HUP -x dnsmasq 2>/dev/null
        fi
        if [ -f /etc/resolv.conf.bak.ikev2 ]; then
            mv /etc/resolv.conf.bak.ikev2 /etc/resolv.conf
        fi
        ;;
esac
""".format(use_dns=use_dns_sh, snippet=sh_escape(snippet_path), state_dir=sh_escape(state_dir))
    os.makedirs(swanctl_dir, exist_ok=True)
    with open(updown_path, "w") as f:
        f.write(updown_script)
    os.chmod(updown_path, 0o755)


OPENVPN_CONFIG_PATH = "/etc/openvpn/bromure.conf"
OPENVPN_AUTH_PATH = "/etc/openvpn/bromure-auth.txt"


# Directives an imported .ovpn may not carry: OpenVPN runs as root, and
# these run code (script hooks, plugins, the ip binary it calls), open a
# control socket, pull in other files, or write and chdir anywhere. The
# config is VPN data the user downloaded or pasted, not a root script.
OPENVPN_FORBIDDEN = frozenset({
    "script-security", "up", "down", "route-up", "route-pre-down", "ipchange",
    "tls-verify", "tls-crypt-v2-verify", "auth-user-pass-verify",
    "client-connect", "client-disconnect", "learn-address",
    "plugin", "iproute", "ifconfig-noexec-cmd", "dns-updown",
    # Load a shared library, by path, into the root process (an OpenSSL
    # engine or provider, a PKCS#11 module) — `--script-security` doesn't
    # cover these. The other pkcs11-* options only serve such a module.
    "engine", "providers", "pkcs11-providers", "show-pkcs11-ids",
    "management", "management-client", "management-client-auth",
    "management-hold", "management-query-passwords", "management-forget-disconnect",
    "management-external-key", "management-external-cert",
    "config", "cd", "chroot", "tmp-dir", "daemon", "writepid",
    # Write a file of the config's choosing, as root.
    "log", "log-append", "status", "replay-persist", "tls-export-cert",
    "ifconfig-pool-persist", "genkey", "memstats",
    # One-shot modes instead of a tunnel: create or delete a tun device
    # (another VPN's), a crypto self-test.
    "mktun", "rmtun", "test-crypto",
    "auth-user-pass",
})

def _sends_a_file(name, tokens):
    """The option reads a FILE the profile names and sends its contents to
    a host the profile names: a proxy's username/password file —
    `http-proxy host port <file>`, `socks-proxy host port <file>`,
    `http-proxy-user-pass <file>` (only its inline block is the profile's
    own text). Root reads any file, so that was /etc/shadow to the proxy."""
    if name == "http-proxy":
        return len(tokens) > 3 and tokens[3] not in ("auto", "auto-nct")
    if name == "socks-proxy":
        return len(tokens) > 3
    return name == "http-proxy-user-pass"


# OpenVPN reads its config with fgets() into a 257-byte buffer (an inline
# block's lines into 256): a longer line is read as several, the part past
# the cut parsed as a line of its own. Kept lines stay below both. A
# <connection> body is reparsed with buf_parse() into 256 bytes, which keeps
# a 255-byte line whole and splits (and loses a byte of) a longer one.
OPENVPN_LINE_MAX = 255

_C_SPACE = " \t\n\v\f\r"


def openvpn_parse_line(line):
    """The tokens OpenVPN's parse_line() (2.6, options.c) makes of
    ``line``, or None where it refuses the line (and ignores it): quotes
    and backslashes are undone the same way, so ``"log"``, ``'log'`` and
    ``l\\og`` all read as ``log``. A comment ends the line where a token
    would start."""
    INITIAL, QUOTED, UNQUOTED, SQUOTED = 0, 1, 2, 4
    tokens, parm = [], []
    state, backslash = INITIAL, False
    for ch in line + "\0":
        out = None
        if not backslash and ch == "\\" and state != SQUOTED:
            backslash = True
        else:
            space = ch == "\0" or ch in _C_SPACE
            done = False
            if state == INITIAL:
                if not space:
                    if ch in ";#":
                        break
                    if not backslash and ch == '"':
                        state = QUOTED
                    elif not backslash and ch == "'":
                        state = SQUOTED
                    else:
                        out, state = ch, UNQUOTED
            elif state == UNQUOTED:
                if not backslash and space:
                    done = True
                else:
                    out = ch
            elif state == QUOTED:
                if not backslash and ch == '"':
                    done = True
                else:
                    out = ch
            elif state == SQUOTED:
                if ch == "'":
                    done = True
                else:
                    out = ch
            if done:
                tokens.append("".join(parm))
                parm, state = [], INITIAL
            if backslash and out is not None and not (out in '\\"' or out == "\0" or out in _C_SPACE):
                return None          # "Bad backslash usage": the line is ignored
            backslash = False
        if out is not None:
            if out == "\0":
                break
            parm.append(out)
        if ch == "\0":
            break
    if state != INITIAL:
        return None                  # an unclosed quote: ignored
    return tokens


def _inline_piece_ends_block(line, close):
    """Whether any piece OpenVPN's read_inline_file reads of ``line``
    (fgets into 256 bytes: at most 255, the newline counted) starts, leading
    spaces off, with ``close``."""
    data = (line + "\n").encode("utf-8")
    tag = close.encode("utf-8")
    space = _C_SPACE.encode("ascii")
    for i in range(0, len(data), OPENVPN_LINE_MAX):
        if data[i:i + OPENVPN_LINE_MAX].lstrip(space).startswith(tag):
            return True
    return False


# Inline blocks whose content is base64 or hex (a key, a certificate): a
# line can be split anywhere without changing what it decodes to. Not
# <http-proxy-user-pass> or <auth-user-pass>, whose lines are records (a
# username, then a password) that a split would cut in two.
OPENVPN_SPLITTABLE_BLOCKS = {
    "ca", "cert", "extra-certs", "key", "dh", "pkcs12", "crl-verify",
    "tls-auth", "tls-crypt", "tls-crypt-v2", "secret",
}


def _split_utf8(line, limit):
    """``line`` cut into pieces of at most ``limit`` UTF-8 bytes, never
    inside a character."""
    pieces, cur = [], ""
    for ch in line:
        if len((cur + ch).encode("utf-8")) > limit:
            pieces.append(cur)
            cur = ""
        cur += ch
    return pieces + [cur]


def sanitize_ovpn(text, connection_body=False):
    """``text`` without the forbidden directives, read the way OpenVPN 2.6
    reads them (``up x``, ``--up x``, ``"up" x``, ``u\\p x`` alike), inline
    blocks (<ca>…</ca>) kept as they are and ended where OpenVPN ends them.
    Lines OpenVPN would split or ignore are dropped, so every line written
    is parsed by OpenVPN exactly as here. Returns (lines, dropped names).
    ``connection_body``: ``text`` is a <connection> block's body, which
    OpenVPN reads with buf_parse (see OPENVPN_LINE_MAX)."""
    out, dropped = [], []
    close, keep = None, True        # inside an inline block: its close tag
    block = None                    # a <connection> block's lines, sanitized on close
    lines = text.splitlines()
    block_name = None               # the inline block `close` ends, lowercased
    for i, line in enumerate(lines):
        if i == 0 and line.startswith("\ufeff"):
            line = line[1:]
        if "\0" in line:
            dropped.append("(a binary line)")
            continue
        size = len(line.encode("utf-8"))
        if connection_body or block is not None:
            # buf_parse: up to 255 bytes is one line, longer is split.
            if size > OPENVPN_LINE_MAX:
                dropped.append("(an overlong line)")
                continue
        elif size >= OPENVPN_LINE_MAX:
            # Inside a certificate or key block OpenVPN reads a long line in
            # pieces and joins them again: kept — unless one of the pieces
            # would end the block, and the rest of the line be read as
            # options. Anywhere else, the cut-off part would be an option.
            if close is None or not keep \
                    or _inline_piece_ends_block(line, close):
                dropped.append("(an overlong line)")
                continue
            out.append(line)
            continue
        if close is not None:
            # OpenVPN ends the block at the first line that, leading
            # spaces off, STARTS with the close tag.
            ends = line.lstrip(_C_SPACE).startswith(close)
            if block is not None and not ends:
                block.append(line)
                continue
            if block is not None:
                # A <connection> block holds options too (OpenVPN parses it
                # like a config: proxies, remotes) — sanitized the same way.
                inner, more = sanitize_ovpn("\n".join(block), connection_body=True)
                out.extend(inner)
                dropped.extend(more)
                block = None
            nxt = lines[i + 1] if i + 1 < len(lines) else None
            if keep and connection_body and not ends and size == OPENVPN_LINE_MAX \
                    and block_name in OPENVPN_SPLITTABLE_BLOCKS \
                    and nxt is not None and not nxt.lstrip(_C_SPACE).startswith(close):
                # A block nested in <connection> is read back (in_src_get)
                # into 256 bytes, which gives a 255-byte line no newline: the
                # next line (a key or certificate footer) is glued onto it.
                # Two lines, each short enough to get its newline back.
                out.extend(_split_utf8(line, OPENVPN_LINE_MAX - 1))
                continue
            if keep:
                out.append(line)
            if ends:
                close = None
            continue
        tokens = openvpn_parse_line(line)
        if not tokens:
            if tokens is None:
                dropped.append("(a line OpenVPN can't parse)")
            else:
                out.append(line)     # blank, or a comment
            continue
        name = tokens[0]
        if len(name) >= 3 and name.startswith("--"):
            name = name[2:]
        # Whether the line opens an inline block is decided BEFORE the
        # unwrap below (check_inline_file runs first): `setenv opt <ca>`
        # opens none, and the lines after it are options.
        opens_block = len(tokens) == 1
        # OpenVPN runs `setenv opt <directive> …` as `<directive> …` (only
        # an unknown name is then forgiven): the directive is what's checked.
        # Repeated, and with `--` stripped, past what OpenVPN itself does.
        while name.lower() == "setenv" and len(tokens) >= 3 and tokens[1].lower() == "opt":
            tokens = tokens[2:]
            name = tokens[0]
            if len(name) >= 3 and name.startswith("--"):
                name = name[2:]
        inline = opens_block and len(name) >= 2 and name[0] == "<" and name[-1] == ">"
        if inline:
            name = name[1:-1]
            close = "</%s>" % name
            block_name = name.lower()
        keep = name.lower() not in OPENVPN_FORBIDDEN and not name.lower().startswith("pkcs11-")
        if keep and not inline and _sends_a_file(name.lower(), tokens):
            keep = False
        if keep:
            out.append(line)
            if inline and name.lower() == "connection":
                block = []
        else:
            dropped.append(name.lower())   # an inline one: the whole block
    return out, dropped


def write_openvpn_config(cfg, ovpn_config):
    """Write the user's .ovpn plus a credentials file when username/password
    auth is configured. openvpn-agent runs the client against this config."""
    os.makedirs("/etc/openvpn", exist_ok=True)

    username = (cfg.get("openVPNUsername") or "").strip()
    password = cfg.get("openVPNPassword") or ""

    # Drop what may not run as root (OPENVPN_FORBIDDEN), and any
    # auth-user-pass the user pasted — re-pointed at our own credentials
    # file so the client never blocks on a prompt. Every other line stays
    # verbatim, inline <ca>/<cert>/<key> blocks included.
    cleaned, dropped = sanitize_ovpn(ovpn_config)
    dropped = sorted(set(dropped) - {"auth-user-pass"})
    if dropped:
        print("config-agent: dropped OpenVPN directives that would run as root: %s"
              % ", ".join(dropped), file=sys.stderr)
    if username:
        cleaned.append(f"auth-user-pass {OPENVPN_AUTH_PATH}")

    with open(OPENVPN_CONFIG_PATH, "w") as f:
        f.write("\n".join(cleaned) + "\n")
    os.chmod(OPENVPN_CONFIG_PATH, 0o600)

    if username:
        with open(OPENVPN_AUTH_PATH, "w") as f:
            f.write(f"{username}\n{password}\n")
        os.chmod(OPENVPN_AUTH_PATH, 0o600)
    else:
        # Cert-only config — make sure no stale credentials file lingers.
        try:
            os.unlink(OPENVPN_AUTH_PATH)
        except FileNotFoundError:
            pass


def write_dynamic_policy(cfg):
    """Write session-specific Chrome enterprise policy (media capture, WebRTC)."""
    policy = {}

    # Block Web Notifications outright. Setting 2 (= block) both prevents
    # sites from showing notifications AND suppresses the "<site> wants to
    # display notifications" permission prompt — pure noise in an ephemeral
    # throwaway session nobody returns to.
    policy["DefaultNotificationsSetting"] = 2

    # Media capture: allow only when the corresponding device is enabled
    policy["VideoCaptureAllowed"] = bool(cfg.get("webcam"))
    policy["AudioCaptureAllowed"] = bool(cfg.get("microphone"))

    # Kill WebRTC entirely when both webcam and microphone are off
    if not cfg.get("webcam") and not cfg.get("microphone"):
        policy["WebRtcIPHandlingPolicy"] = "disable_non_proxied_udp"
        policy["WebRtcUdpPortRange"] = "0-0"
        policy["WebRtcLocalIpsAllowedUrls"] = []

    # Block all downloads at the browser level
    if cfg.get("blockDownloads"):
        policy["DownloadRestrictions"] = 3  # Block all downloads

    # Disable Chrome's built-in password manager when our credential bridge handles passwords
    if cfg.get("passwords"):
        policy["PasswordManagerEnabled"] = False
        policy["AutofillCreditCardEnabled"] = False
        policy["CredentialProviderPromoEnabled"] = False

    # When user extensions are configured, use ExtensionSettings policy
    # to force-install them. Chrome handles the download, installation,
    # and DNR rule compilation — no unpacking needed.
    _VALID_EXT_ID = re.compile(r"^[a-p]{32}$")
    ext_ids = [eid for eid in cfg.get("userExtensionIDs", []) if _VALID_EXT_ID.match(eid)]
    if ext_ids:
        policy["ExtensionsToolbarAccessEnabled"] = True
        ext_settings = {}
        for ext_id in ext_ids:
            ext_settings[ext_id] = {
                "installation_mode": "force_installed",
                "update_url": "https://clients2.google.com/service/update2/crx",
                "toolbar_pin": "force_pinned",
            }
        policy["ExtensionSettings"] = ext_settings

    # Chrome Enterprise Core (Google Workspace) enrollment: the admin's
    # enrollment token makes branded Chrome register with the Admin
    # console as a managed browser. Chromium ships no CBCM client — the
    # host UI steers the profile to Chrome before sending the token, and
    # the gate here keeps a stray token from landing in a Chromium
    # session's policies.
    if cfg.get("chromeEnrollmentToken") and browser_binary(cfg) == "google-chrome-stable":
        # On Linux the CBCM controller does NOT read this from managed
        # policy JSON (that path is Windows-registry/Mac-plist only) — it
        # wants a dedicated plain-text file, and without it enrollment is
        # skipped silently while chrome://policy still shows the token as
        # loaded ("Enrollment token =" empty in chrome://policy/logs).
        # https://support.google.com/chrome/a/answer/9301891
        # Keep the policy row too: it makes the token visible to admins.
        policy["CloudManagementEnrollmentToken"] = cfg["chromeEnrollmentToken"]
        enroll_dir = "/etc/opt/chrome/policies/enrollment"
        os.makedirs(enroll_dir, exist_ok=True)
        with open(os.path.join(enroll_dir, "CloudManagementEnrollmentToken"), "w") as f:
            f.write(cfg["chromeEnrollmentToken"])

    policy_path = "/etc/chromium/policies/managed/session.json"
    os.makedirs(os.path.dirname(policy_path), exist_ok=True)
    with open(policy_path, "w") as f:
        json.dump(policy, f)


# ---------------------------------------------------------------------------
# DNS upstream hijack probe
# ---------------------------------------------------------------------------
#
# dnsmasq's upstream is pinned to Cloudflare (`no-resolv` + server=1.1.1.1 /
# 1.0.0.1, or 1.1.1.2 / 1.0.0.2 for malware blocking). Some networks —
# corporate FortiGate "DNS filter" deployments, hotel captive portals —
# intercept UDP/53 to third-party resolvers and answer EVERY name with a
# sinkhole IP (or drop the query). Every ad-blocking / malware-blocking /
# WARP / WireGuard profile then resolves every site to the sinkhole, squid
# tunnels the CONNECT to a box presenting a self-signed cert, and Chromium
# shows NET::ERR_CERT_AUTHORITY_INVALID on every page — while the VPN
# button says "Connected", so it reads as a VPN bug. The plain path (squid →
# resolv.conf → host stub) is immune because the host resolver is the LAN's
# own.
#
# So before dnsmasq starts, ask the pinned upstream a canary whose answer is
# known and fall back to the host stub's nameservers when the answer is wrong
# or missing. The upstreams live in dnsmasq's resolv-file (upstream.conf, see
# pihole.conf) — the one thing dnsmasq re-reads on SIGHUP — so this rewrite
# would also take effect at runtime; at boot we simply do it before launch.
DNS_CANARY = "one.one.one.one"
DNS_CANARY_ANSWERS = {"1.1.1.1", "1.0.0.1"}
DNS_PROBE_TIMEOUT = 2.0
DNSMASQ_UPSTREAM = "/etc/dnsmasq.d/upstream.conf"   # dnsmasq resolv-file
DNS_FALLBACK_MARKER = "/tmp/bromure/dns-upstream-fallback"


def _dns_a_query(name):
    """Minimal recursive A query. Returns (id, packet)."""
    qid = int.from_bytes(os.urandom(2), "big")
    qname = b"".join(bytes([len(p)]) + p.encode() for p in name.split(".")) + b"\x00"
    return qid, struct.pack("!HHHHHH", qid, 0x0100, 1, 0, 0, 0) + qname + struct.pack("!HH", 1, 1)


def _dns_skip_name(pkt, i):
    """Index just past the (possibly compressed) name starting at pkt[i]."""
    while True:
        length = pkt[i]
        if length == 0:
            return i + 1
        if length & 0xC0 == 0xC0:
            return i + 2
        i += length + 1


def _dns_a_answers(pkt):
    """A records in a DNS response. Best-effort: [] on anything malformed."""
    try:
        qdcount, ancount = struct.unpack("!HH", pkt[4:8])
        i = 12
        for _ in range(qdcount):
            i = _dns_skip_name(pkt, i) + 4
        out = []
        for _ in range(ancount):
            i = _dns_skip_name(pkt, i)
            rtype, _rclass, _ttl, rdlen = struct.unpack("!HHIH", pkt[i:i + 10])
            i += 10
            if rtype == 1 and rdlen == 4:
                out.append(".".join(str(b) for b in pkt[i:i + 4]))
            i += rdlen
        return out
    except (struct.error, IndexError):
        return []


def probe_dns_upstreams(servers, timeout=DNS_PROBE_TIMEOUT):
    """Send the canary to every server at once. Returns (server, None) for the
    first one whose answer is right, else (None, details) — `details` says
    what each server did, for the boot log."""
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    pending = {}   # query id → server
    bad = {}       # server → wrong answers
    for srv in servers:
        qid, pkt = _dns_a_query(DNS_CANARY)
        try:
            sock.sendto(pkt, (srv, 53))
            pending[qid] = srv
        except OSError as e:
            bad[srv] = f"send failed ({e})"
    deadline = time.monotonic() + timeout
    while pending:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        sock.settimeout(remaining)
        try:
            data, _ = sock.recvfrom(512)
        except socket.timeout:
            break
        except OSError:
            continue
        if len(data) < 12:
            continue
        srv = pending.pop(struct.unpack("!H", data[:2])[0], None)
        if srv is None:
            continue
        answers = _dns_a_answers(data)
        if set(answers) & DNS_CANARY_ANSWERS:
            sock.close()
            return srv, None
        bad[srv] = f"answered {', '.join(answers) or 'no A record'}"
    sock.close()
    for srv in pending.values():
        bad[srv] = "no reply"
    details = "; ".join(f"{srv} {what}" for srv, what in bad.items())
    return None, f"{DNS_CANARY} → {details}"


def resolv_conf_nameservers():
    """IPv4 nameservers from /etc/resolv.conf (the host stub, normally)."""
    out = []
    try:
        with open("/etc/resolv.conf") as f:
            for line in f:
                parts = line.split()
                if (len(parts) >= 2 and parts[0] == "nameserver"
                        and ":" not in parts[1] and not parts[1].startswith("127.")):
                    out.append(parts[1])
    except OSError:
        pass
    return out


def ensure_dnsmasq_upstream_usable(block_malware):
    """Swap dnsmasq's pinned upstreams (upstream.conf) for the host stub when
    the pinned resolver is hijacked or unreachable on this network. Called
    before dnsmasq starts; comments in the file are kept."""
    try:
        with open(DNSMASQ_UPSTREAM) as f:
            lines = f.read().splitlines()
    except OSError as e:
        print(f"config-agent: WARNING: cannot read {DNSMASQ_UPSTREAM}: {e}", file=sys.stderr)
        return
    pinned = [l.split()[1] for l in lines
              if l.startswith("nameserver") and len(l.split()) >= 2]
    if not pinned:
        return
    good, details = probe_dns_upstreams(pinned)
    if good:
        return
    fallback = resolv_conf_nameservers()
    if not fallback:
        print(f"config-agent: WARNING: DNS upstream unusable ({details}) and "
              "resolv.conf has no nameserver to fall back to", file=sys.stderr)
        return
    kept = [l for l in lines if not l.startswith("nameserver")]
    kept += [f"nameserver {ns}" for ns in fallback]
    try:
        with open(DNSMASQ_UPSTREAM, "w") as f:
            f.write("\n".join(kept) + "\n")
    except OSError as e:
        print(f"config-agent: WARNING: cannot rewrite {DNSMASQ_UPSTREAM}: {e}", file=sys.stderr)
        return
    note = (" — malware-blocking DNS (1.1.1.2) is unavailable on this network"
            if block_malware else "")
    msg = ("this network intercepts DNS to public resolvers "
           f"({details}); dnsmasq will use the host resolver {', '.join(fallback)} "
           f"instead{note}")
    print(f"config-agent: WARNING: {msg}", file=sys.stderr)
    # Marker for diagnostics and the E2E suite (a missing 1.1.1.2 upstream is
    # expected on such a network, not a regression).
    try:
        with open(DNS_FALLBACK_MARKER, "w") as f:
            f.write(msg + "\n")
    except OSError:
        pass


def configure_services(cfg, ca_count):
    """Start DNS/proxy/WARP services. Returns list of background PIDs to wait on."""
    bg_pids = []
    # PIDs we don't need to wait for before Chrome starts
    fire_and_forget = []

    # VPN NIC MTU. Every VPN tunnels over eth0 and needs headroom the default
    # 1280 floor denies it: WARP's MASQUE tunnel collapses to 65-90% packet
    # loss under load ("connects but no page loads"), and WireGuard / OpenVPN /
    # IKEv2 lose throughput or fragment (the 1280 clamp is the suspected cause
    # of the slow IKE_AUTH handshake). Measured on a 1500 LAN: WARP eth0=1280 →
    # 0 B/s, 65-87% loss; eth0=1400 → ~20 MB/s, 0.01% loss. 1400 (not 1500)
    # keeps headroom for a reduced-MTU host uplink — the same reason the global
    # default stays 1280 (VMConfig.resolvedNICMTU). It can't be set via the host
    # DHCP server because the pre-warm VMPool leases the VM at 1280 before any
    # profile claims it, so the host can't know a VPN is wanted at DHCP time.
    #
    # We only DROP A MARKER here; two consumers actually set the MTU, because
    # two things clamp eth0 back to 1280 after config-agent runs:
    #   • xinitrc is the LAST setter at boot (`doas ip link set … mtu $MTU`,
    #     default 1280) — it reads this marker and raises $MTU to it.
    #   • dhclient re-applies DHCP option 26 (1280) on every lease event — its
    #     exit-hook (/etc/dhcp/dhclient-exit-hooks.d/bromure-vpn-mtu) re-asserts
    #     this marker after each renewal, which xinitrc never sees.
    # A direct `ip link set` here is pointless — xinitrc clobbers it. Only VPN
    # profiles get the marker; plain profiles keep the 1280 floor. Both
    # consumers only ever RAISE, so a larger vm.mtu the user pinned is safe.
    vpn_enabled = bool(
        cfg.get("enableWarp") or cfg.get("wireGuardConfig")
        or cfg.get("openVPNConfig") or cfg.get("enableIKEv2"))
    if vpn_enabled:
        os.makedirs("/tmp/bromure", exist_ok=True)
        try:
            with open(NIC_MTU_MARKER, "w") as f:
                f.write(f"{VPN_NIC_MTU}\n")
        except OSError as e:
            print(f"config-agent: WARNING: cannot write {NIC_MTU_MARKER}: {e}",
                  file=sys.stderr)
        # Also set it directly. xinitrc (which reads the marker) is normally the
        # last setter at boot, but the pre-warm pool makes the config-agent vs
        # xinitrc ordering unguaranteed; this covers the case where xinitrc's
        # `ip link set` already ran (marker still absent → it used 1280) before
        # this point. Only raises; a larger pinned vm.mtu is left alone.
        try:
            cur_mtu = int(open("/sys/class/net/eth0/mtu").read().strip())
        except (OSError, ValueError):
            cur_mtu = 0
        if 0 < cur_mtu < VPN_NIC_MTU:
            run(f"ip link set dev eth0 mtu {VPN_NIC_MTU}")

    # WARP: write markers for warp-agent.  When WARP is enabled, we start
    # dbus + warp-svc now so the VPN can connect during boot.  The
    # warp-agent finishes setup (registration, mode, port) and connects.
    # Routing is controlled by the /tmp/bromure/warp-active flag file —
    # toggling is instant with no process swap.
    if cfg.get("enableWarp"):
        open("/tmp/bromure/warp-boot-setup", "w").close()
        if cfg.get("warpAutoConnect"):
            open("/tmp/bromure/warp-auto-connect", "w").close()

        # Start dbus (required by warp-svc)
        rc, _ = run("pgrep -x dbus-daemon")
        if rc != 0:
            run("rm -f /run/dbus/dbus.pid")
            run("/usr/bin/dbus-daemon --system")

        # Start warp-svc early so it can boot while Chrome starts
        # Skip if warp-agent already started it (both race at boot).
        if os.path.isfile("/bin/warp-svc") and run("pgrep -x warp-svc")[0] != 0:
            # warp-svc also keeps its own logs and stats files here (~2.3 MB
            # an hour in total). Point them at /dev/null before it starts:
            # it writes through the links and keeps them. Same list as
            # warp-agent.py's WARP_LOG_FILES, which covers its own spawn.
            warp_lib = "/var/lib/cloudflare-warp"
            os.makedirs(warp_lib, exist_ok=True)
            for name in ("cfwarp_service_log.txt",
                         "cfwarp_service_connection_stats.txt",
                         "cfwarp_service_network_health_stats.txt",
                         "cfwarp_route_change_log.txt",
                         "cfwarp_service_dns_stats.txt",
                         "cfwarp_service_dynamic_log.txt",
                         "cfwarp_daemon_dns.txt"):
                path = os.path.join(warp_lib, name)
                try:
                    if os.path.lexists(path):
                        os.unlink(path)
                    os.symlink("/dev/null", path)
                except OSError as e:
                    print(f"config-agent: warp log link {name}: {e}", file=sys.stderr)
            warp_env = dict(os.environ, LANG="C", LC_ALL="C", LANGUAGE="C")
            # warp-svc logs ~4 MB/hour to stdout; keep it off the disk.
            subprocess.Popen(
                ["/bin/warp-svc"],
                env=warp_env,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL)

    # WireGuard: write config and boot markers for wireguard-agent.
    # The agent handles bringing up the wg0 tunnel at boot and on
    # enable/disable commands.  wg-quick routes all guest traffic
    # through the tunnel at the kernel level — no proxy changes needed.
    wg_config = cfg.get("wireGuardConfig")
    if wg_config:
        os.makedirs("/etc/wireguard", exist_ok=True)
        with open("/etc/wireguard/wg0.conf", "w") as f:
            f.write(wg_config)
        os.chmod("/etc/wireguard/wg0.conf", 0o600)
        open("/tmp/bromure/wireguard-boot-setup", "w").close()
        if cfg.get("wireGuardAutoConnect"):
            open("/tmp/bromure/wireguard-auto-connect", "w").close()

    # OpenVPN: write the .ovpn (+ credentials file when the config uses
    # auth-user-pass) and boot markers for openvpn-agent.  The agent runs
    # the openvpn client, which routes all guest traffic through tun0.
    ovpn_config = cfg.get("openVPNConfig")
    if ovpn_config:
        write_openvpn_config(cfg, ovpn_config)
        open("/tmp/bromure/openvpn-boot-setup", "w").close()
        if cfg.get("openVPNAutoConnect"):
            open("/tmp/bromure/openvpn-auto-connect", "w").close()

    # IKEv2/IPsec: write swanctl.conf, start charon, and load config.
    if cfg.get("enableIKEv2"):
        write_ikev2_config(cfg)
        # Copy custom CAs into strongSwan's trust store before loading config
        if ca_count > 0:
            os.makedirs("/etc/swanctl/x509ca", exist_ok=True)
            subprocess.run(
                "cp /tmp/bromure/custom-cas/*.crt /etc/swanctl/x509ca/ 2>/dev/null",
                shell=True)
        # Start charon and load the config now so it's ready for the agent
        subprocess.run("ipsec start 2>/dev/null", shell=True)
        # Wait for charon socket to appear
        for _ in range(20):
            if os.path.exists("/var/run/charon.vici"):
                break
            time.sleep(0.5)
        subprocess.run("swanctl --load-all 2>/dev/null", shell=True)
        open("/tmp/bromure/ikev2-boot-setup", "w").close()
        if cfg.get("ikev2AutoConnect"):
            open("/tmp/bromure/ikev2-auto-connect", "w").close()

    # Webcam setup (background)
    if cfg.get("webcam"):
        pid = os.fork()
        if pid == 0:
            subprocess.run(
                "modprobe v4l2loopback video_nr=0 card_label='Bromure Camera' exclusive_caps=1 2>/dev/null;"
                "for i in $(seq 1 30); do [ -e /dev/video0 ] && break; sleep 0.1; done;"
                "chown root:video /dev/video0 2>/dev/null; chmod 660 /dev/video0 2>/dev/null",
                shell=True)
            os._exit(0)
        bg_pids.append(pid)

    # Custom CAs (background)
    if ca_count > 0:
        pid = os.fork()
        if pid == 0:
            # Copy CAs to system trust store, then update system + Chrome nssdb
            subprocess.run(
                "cp /tmp/bromure/custom-cas/*.crt /usr/local/share/ca-certificates/ 2>/dev/null",
                shell=True)
            subprocess.run("update-ca-certificates 2>/dev/null", shell=True)
            subprocess.run(
                "mkdir -p /home/chrome/.pki/nssdb;"
                "for f in /usr/local/share/ca-certificates/*.crt; do "
                "[ -f \"$f\" ] && certutil -d sql:/home/chrome/.pki/nssdb -A -t 'C,,' "
                "-n \"$(basename \"$f\" .crt)\" -i \"$f\" 2>/dev/null; done;"
                "chown -R chrome:chrome /home/chrome/.pki",
                shell=True)
            os._exit(0)
        bg_pids.append(pid)

    # DNS/proxy (synchronous — needed before Chrome)
    #
    # Squid always runs (unless a custom external proxy is configured).
    # It routes through proxychains → :40001 (routing-socks).
    has_custom_proxy = bool(cfg.get("proxyHost"))

    # Wait for eth0 to get an IP via DHCP before starting Squid.
    # config-agent starts via inittab concurrently with the networking service,
    # and Squid reads /etc/resolv.conf at startup and caches DNS servers.
    # If DHCP hasn't completed yet, resolv.conf is stale/empty and DNS fails.
    if not has_custom_proxy:
        for _attempt in range(50):  # up to 5 seconds
            rc, out = run("ip -4 addr show dev eth0 scope global")
            if rc == 0 and "inet " in out:
                break
            time.sleep(0.1)
        else:
            print("config-agent: WARNING: eth0 has no IP after 5s, network may not work",
                  file=sys.stderr)

    has_wireguard = bool(cfg.get("wireGuardConfig"))

    if cfg.get("blockMalware"):
        # Cloudflare's malware-blocking resolvers go into dnsmasq's upstream
        # file (its resolv-file; pihole.conf carries no server= lines).
        run(f"sed -i 's/^nameserver 1\\.1\\.1\\.1$/nameserver 1.1.1.2/' {DNSMASQ_UPSTREAM}")
        run(f"sed -i 's/^nameserver 1\\.0\\.0\\.1$/nameserver 1.0.0.2/' {DNSMASQ_UPSTREAM}")

    # For WireGuard profiles without ad-blocking: strip addn-hosts so dnsmasq
    # acts as a pure DNS forwarder.  wireguard-agent swaps the upstream file
    # at connect/disconnect time and SIGHUPs dnsmasq.  We don't strip for
    # other profiles (WARP, ad-blocking) to preserve their existing DNS
    # behaviour.
    if has_wireguard and not cfg.get("adBlocking"):
        run("sed -i '/^addn-hosts/d' /etc/dnsmasq.d/pihole.conf")

    # Start dnsmasq when needed.
    # WireGuard always needs it: squid must use a local resolver so wireguard-agent
    # can switch DNS upstreams at runtime without touching squid (squid does not
    # handle SIGHUP cleanly in foreground -N mode).
    needs_dnsmasq = (cfg.get("adBlocking") or cfg.get("blockMalware")
                     or cfg.get("enableWarp") or has_wireguard)
    if needs_dnsmasq and not has_custom_proxy:
        # On a DNS-hijacking LAN the pinned Cloudflare upstream answers every
        # name with a sinkhole; swap in the host stub before launch (see the
        # probe above).
        ensure_dnsmasq_upstream_usable(bool(cfg.get("blockMalware")))
        run("dnsmasq -C /etc/dnsmasq.d/pihole.conf")

    # Configure squid DNS.
    # For WireGuard profiles: always point squid at dnsmasq so the DNS upstream
    # can be switched without reloading squid.
    # For ad-blocking / malware-blocking: same (as before).
    # For everything else (WARP without ad-blocking, plain profiles): delete the
    # line so squid uses resolv.conf directly — preserving the original behaviour.
    if cfg.get("adBlocking") or cfg.get("blockMalware") or has_wireguard:
        run("sed -i 's/^dns_nameservers.*/dns_nameservers 127.0.0.1/' /etc/squid/squid.conf")
    else:
        run("sed -i '/^dns_nameservers/d' /etc/squid/squid.conf")

    # Start routing-socks.py on :40001 — proxychains always points here.
    # It switches per-connection between warp-svc (:40000) and direct
    # based on /tmp/bromure/warp-active flag.  Without WARP, the flag
    # never exists so all connections go direct.
    if not has_custom_proxy:
        subprocess.Popen(
            ["/usr/local/bin/resilient-launch.sh",
             "/usr/local/bin/routing-socks.py"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

        # Private-image experiment only. Candidate scripts are deliberately
        # not shipped by setup.sh; an opted-in image must install them first.
        with open('/proc/cmdline') as kernel_options:
            squid_command = squid_launch_command(kernel_options.read())

        # Candidate supervisor stops Squid before removing its redirect rules.
        # A failure is restarted in the selected mode, never by direct fallback.
        subprocess.Popen(
            ["/usr/local/bin/resilient-launch.sh"] + squid_command,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    # Profile preferences. Persistent profiles use their mounted dir;
    # ephemeral Chrome sessions use the non-default dir we point Chrome at
    # so remote debugging works (see the --user-data-dir logic above).
    profile_dir = cfg.get("profileDir")
    if not profile_dir and browser_binary(cfg) == "google-chrome-stable":
        profile_dir = EPHEMERAL_CHROME_DIR
    if profile_dir:
        prefs_dir = f"{profile_dir}/Default"
        prefs_file = f"{prefs_dir}/Preferences"
        if not os.path.exists(prefs_file):
            os.makedirs(prefs_dir, exist_ok=True)
            run(f"cp /home/chrome/.config/chromium/Default/Preferences {prefs_file}")
            run(f"chown -R chrome:chrome {profile_dir}")
        if os.path.exists(prefs_file):
            run(f"sed -i 's/\"exit_type\":\"Crashed\"/\"exit_type\":\"Normal\"/' {prefs_file}")
            run(f"sed -i 's/\"exited_cleanly\":false/\"exited_cleanly\":true/' {prefs_file}")

    return bg_pids, fire_and_forget


def main():
    os.makedirs("/tmp/bromure", exist_ok=True)

    # Sync system clock from the PL031 hardware RTC immediately on boot.
    # Alpine VMs start with the clock frozen at base-image build time; the RTC
    # (backed by the host's wall clock) has the real time.  TLS certificate
    # validation and WireGuard handshakes both fail with a wrong clock, so this
    # must happen before squid, dnsmasq, or Chromium start.
    os.system("hwclock --hctosys 2>/dev/null")

    # Connect to host on vsock (retry until host listener is ready).
    sock = None
    while True:
        try:
            s = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
            s.connect((HOST_CID, VSOCK_PORT))
            sock = s
            break
        except (ConnectionRefusedError, ConnectionResetError, OSError):
            s.close()
            time.sleep(0.1)
    print("config-agent: connected to host", file=sys.stderr)

    # Read length-prefixed JSON: [u32be length][json payload]
    hdr = b""
    while len(hdr) < 4:
        hdr += sock.recv(4 - len(hdr))
    length = struct.unpack(">I", hdr)[0]

    data = b""
    while len(data) < length:
        data += sock.recv(min(65536, length - len(data)))

    cfg = json.loads(data.decode("utf-8"))
    print(f"config-agent: received config ({length} bytes)", file=sys.stderr)

    # Sync system clock from host-provided Unix timestamp.
    # hwclock --hctosys (called earlier) relies on the rtc-pl031 kernel module,
    # which may not load if the Alpine linux-lts package was updated since the
    # module was compiled (kernel version mismatch).  Injecting the timestamp
    # directly from the host config is a reliable fallback that works regardless
    # of RTC availability and requires no ongoing KVER maintenance.
    if ts := cfg.get("currentTime"):
        os.system(f"date -s @{int(ts)} >/dev/null 2>&1")
        print(f"config-agent: clock set from host time ({int(ts)})", file=sys.stderr)

    # Drop the app version on disk so the EV native-messaging stub can
    # synthesize `Bromure-<version>` as the reported device identity
    # without changing the kernel hostname (which would race X's
    # Xauthority and crash Chromium).
    write_bromure_version(cfg)

    # No global wait_for_on_boot — only WARP-dependent paths wait internally.

    # Mount profile disk (if persistent)
    if cfg.get("profileDisk"):
        mount_profile_disk(cfg)

    # Write custom CAs
    ca_count = write_custom_cas(cfg.get("rootCAs"))

    # Managed-profile mTLS client cert → NSS database
    install_managed_mtls(cfg.get("mtls"))

    # Corporate-guard extension's managed-storage config (only when the
    # admin configured corporateWebsites / openExternalInPrivate).
    write_corporate_guard_policy(cfg)

    # File-picker extension runs unconditionally but reads its enabled
    # flag from managed storage — write it so the overlay-vs-real-picker
    # branch is correct from first page load.
    write_file_picker_policy(cfg)

    # Write chrome-env
    write_chrome_env(cfg)

    # Write dynamic Chrome policy (media capture, WebRTC)
    write_dynamic_policy(cfg)

    # Kill pre-started agents for disabled features
    if not cfg.get("fileTransfer"):
        run("pkill -f file-agent.py")
    if not cfg.get("webcam"):
        run("pkill -f webcam-agent.py")
        subprocess.Popen(["rmmod", "v4l2loopback"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    # Start download guard daemon: inotify watcher that deletes files created
    # outside dot-directories in /home/chrome (prevents saving downloads to the VM)
    if cfg.get("blockDownloads"):
        subprocess.Popen(
            ["/usr/local/bin/download-guard.sh"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    # Configure services
    bg_pids, fire_and_forget = configure_services(cfg, ca_count)

    # Wait for tasks that must complete before Chrome (webcam, CAs)
    for pid in bg_pids:
        try:
            os.waitpid(pid, 0)
        except ChildProcessError:
            pass

    # Signal xinitrc
    open("/tmp/bromure/chrome-ready", "w").close()

    # Tell host we're done
    sock.sendall(b"OK")
    sock.close()
    print("config-agent: done", file=sys.stderr)

    # Wait for fire-and-forget tasks (WARP teardown) so we don't leave zombies
    for pid in fire_and_forget:
        try:
            os.waitpid(pid, 0)
        except ChildProcessError:
            pass


if __name__ == "__main__":
    main()
