import Foundation

/// What lets the published guest image (built for virtio devices: virtiofs
/// shares, the virtio vsock transport) boot under Hyper-V unchanged: a small
/// archive appended to the image's own initrd at boot (Linux unpacks
/// concatenated initramfs archives in order), and a few kernel arguments.
///
/// - The shares: HCS has no virtiofs device. Its Plan9 device serves each
///   share over 9P on vsock port 564 (HcsMachine's document), and a oneshot
///   unit mounts every attached one (`bromure.p9=<tags>` on the command line)
///   at the mount point the image's fstab names for its virtiofs tag,
///   before the image's own mount units run. Those find their mount point
///   mounted and are done; everything after them (the meta share's guest
///   agent, the home, the outbox) is the image's, unchanged.
/// - The unit gets into the booted system through /run: `rdinit` hooks one
///   script into the initramfs's init-bottom phase, which copies the unit
///   and its helper into /run/systemd/system (/run is carried over by the
///   switch to the real root), then runs the image's /init as before.
/// - vsock: only one guest-to-host transport may load. The image loads the
///   virtio one (modules-load.d/bromure.conf); here it's blacklisted, and
///   hv_sock (Hyper-V sockets) loaded instead.
// @port-skip linux-only: windows-only: the virtio image under Hyper-V
enum HyperVBootAdapter {
    /// vmcompute's Plan9 server: every share on one port, told apart by name.
    static let plan9Port: UInt32 = 564

    /// The guest NIC's frames: its bridge connects to this host port.
    static let netPort: UInt32 = 5899

    /// The kernel arguments for a boot with these shares attached and, with
    /// `mac`, a NIC.
    // @port-skip linux-only: windows-only: see HyperVBootAdapter
    static func kernelArguments(shareTags: [String], mac: String?) -> String {
        var a = "rdinit=/bromure-hv/rdinit module_blacklist=vmw_vsock_virtio_transport modules-load=hv_sock"
        if !shareTags.isEmpty { a += " bromure.p9=" + shareTags.joined(separator: ",") }
        if let mac { a += " bromure.mac=" + mac }
        // BROMURE_HCS_DEBUG=1: the guest's whole journal on its console
        // (serial.log), for seeing a boot the image keeps quiet.
        if ProcessInfo.processInfo.environment["BROMURE_HCS_DEBUG"] == "1" {
            a += " systemd.show_status=1 systemd.journald.forward_to_console=1 loglevel=6"
        }
        return a
    }

    /// The image's initrd with the adapter appended, at `dest` (made again
    /// when the image's initrd is newer).
    // @port-skip linux-only: windows-only: see HyperVBootAdapter
    static func initrd(original: String, dest: String) throws -> String {
        let fm = FileManager.default
        func mtime(_ p: String) -> Date? { (try? fm.attributesOfItem(atPath: p))?[.modificationDate] as? Date }
        if let d = mtime(dest), let o = mtime(original), d >= o,
           let existing = try? Data(contentsOf: URL(fileURLWithPath: dest)), existing.suffix(archive.count) == archive {
            return dest
        }
        var data = try Data(contentsOf: URL(fileURLWithPath: original))
        // Each archive in a concatenated initramfs starts 4-byte aligned.
        if data.count % 4 != 0 { data.append(Data(count: 4 - data.count % 4)) }
        data.append(archive)
        let tmp = dest + ".tmp"
        try data.write(to: URL(fileURLWithPath: tmp))
        try? fm.removeItem(atPath: dest)
        try fm.moveItem(atPath: tmp, toPath: dest)
        return dest
    }

    /// The appended archive (newc cpio, uncompressed).
    static let archive: Data = {
        var c = Cpio()
        c.directory("bromure-hv")
        c.file("bromure-hv/rdinit", rdinit, mode: 0o755)
        c.file("bromure-hv/bromure-hv-shares.py", sharesHelper, mode: 0o755)
        c.file("bromure-hv/bromure-hv-shares.service", sharesUnit, mode: 0o644)
        c.file("bromure-hv/bromure-hv-net.py", netHelper, mode: 0o755)
        c.file("bromure-hv/bromure-hv-net.service", netUnit, mode: 0o644)
        c.file("bromure-hv/bromure-hv-postinstall.sh", postinstallScript, mode: 0o755)
        c.file("bromure-hv/bromure-hv-postinstall.service", postinstallUnit, mode: 0o644)
        c.file("bromure-hv/bromure-hv-postinstall.target", postinstallTarget, mode: 0o644)
        c.directory("scripts")
        c.directory("scripts/init-bottom")
        c.file("scripts/init-bottom/bromure-hv", initBottom, mode: 0o755)
        return c.finish()
    }()

    static let rdinit = """
        #!/bin/sh
        # Bromure's Windows server (Hyper-V): hooks the init-bottom script
        # below into the initramfs, then runs the image's own /init.
        o=/scripts/init-bottom/ORDER
        if [ -f "$o" ] && ! grep -q bromure-hv "$o"; then
            printf '%s\\n%s\\n' '/scripts/init-bottom/bromure-hv "$@"' '[ -e /conf/param.conf ] && . /conf/param.conf' >> "$o"
        fi
        exec /init "$@"

        """

    static let initBottom = """
        #!/bin/sh
        # Bromure's Windows server (Hyper-V): the shares' unit into the booted
        # system, through /run (carried over by the switch to the real root).
        case "$1" in prereqs) exit 0 ;; esac
        mkdir -p /run/bromure-hv /run/systemd/system/local-fs.target.wants /run/systemd/system/sysinit.target.wants
        cp /bromure-hv/bromure-hv-shares.py /bromure-hv/bromure-hv-net.py /run/bromure-hv/
        cp /bromure-hv/bromure-hv-shares.service /bromure-hv/bromure-hv-net.service /run/systemd/system/
        ln -sf ../bromure-hv-shares.service /run/systemd/system/local-fs.target.wants/bromure-hv-shares.service
        ln -sf ../bromure-hv-net.service /run/systemd/system/sysinit.target.wants/bromure-hv-net.service
        # More units an appended archive brings (BrowserBootAdapter's input agent).
        if [ -d /bromure-hv/units ]; then
            mkdir -p /run/systemd/system/multi-user.target.wants
            for u in /bromure-hv/units/*.service; do
                [ -e "$u" ] || continue
                cp "$u" /run/systemd/system/
                ln -sf "../${u##*/}" "/run/systemd/system/multi-user.target.wants/${u##*/}"
            done
            cp /bromure-hv/*.py /run/bromure-hv/ 2>/dev/null
        fi
        # A bake's postinstall boot (bromure.postinstall): its target and
        # service; the image's own machine-id kept (systemd would commit a
        # new one into the image every workspace starts from) and a
        # journal that stays in memory.
        if grep -q 'bromure.postinstall' /proc/cmdline; then
            cp /bromure-hv/bromure-hv-postinstall.sh /run/bromure-hv/
            cp /bromure-hv/bromure-hv-postinstall.service /bromure-hv/bromure-hv-postinstall.target /run/systemd/system/
            if [ -e "${rootmnt}/etc/machine-id" ]; then cp "${rootmnt}/etc/machine-id" /run/bromure-hv/machine-id.orig; fi
            mkdir -p /run/systemd/journald.conf.d
            printf '[Journal]\\nStorage=volatile\\n' > /run/systemd/journald.conf.d/bromure-hv.conf
        fi
        exit 0

        """

    static let sharesUnit = #"""
        [Unit]
        Description=Bromure: the host's shares over 9P (Hyper-V)
        DefaultDependencies=no
        Conflicts=umount.target
        Before=local-fs.target umount.target
        Before=mnt-bromure\x2dmeta.mount mnt-bromure\x2doutbox.mount home-ubuntu.mount
        Before=mnt-bromure\x2dshare\x2d1.mount mnt-bromure\x2dshare\x2d2.mount mnt-bromure\x2dshare\x2d3.mount mnt-bromure\x2dshare\x2d4.mount
        Before=mnt-bromure\x2dshare\x2d5.mount mnt-bromure\x2dshare\x2d6.mount mnt-bromure\x2dshare\x2d7.mount mnt-bromure\x2dshare\x2d8.mount
        [Service]
        Type=oneshot
        RemainAfterExit=yes
        ExecStart=/usr/bin/python3 -s /run/bromure-hv/bromure-hv-shares.py

        """#

    static let netUnit = #"""
        [Unit]
        Description=Bromure: the NIC, a TAP bridged to the host (Hyper-V)
        DefaultDependencies=no
        After=bromure-hv-shares.service systemd-modules-load.service
        Before=systemd-networkd.service network-pre.target
        Wants=network-pre.target
        Conflicts=shutdown.target
        Before=shutdown.target
        ConditionKernelCommandLine=bromure.mac
        [Service]
        Type=simple
        ExecStart=/usr/bin/python3 -s /run/bromure-hv/bromure-hv-net.py
        Restart=always
        RestartSec=1

        """#

    static let netHelper = #"""
        #!/usr/bin/python3 -s
        # Bromure's Windows server (Hyper-V): the VM's NIC, Hyper-V having no
        # virtio-net here. A TAP named eth0 with the VM's MAC (bromure.mac= on
        # the kernel command line; the image's networkd config takes eth*
        # with DHCP), bridged to the host's switch over a Hyper-V socket to
        # host port 5899: each frame a 4-byte big-endian length, then the frame.
        import fcntl, os, socket, struct, subprocess, sys, threading, time

        PORT = 5899
        mac = None
        with open("/proc/cmdline") as f:
            for arg in f.read().split():
                if arg.startswith("bromure.mac="):
                    mac = arg.split("=", 1)[1]
        if not mac:
            sys.exit(0)
        for m in ("tun", "hv_sock"):
            subprocess.run(["/usr/sbin/modprobe", m], check=False)

        TUNSETIFF = 0x400454CA
        IFF_TAP, IFF_NO_PI = 0x0002, 0x1000
        tap = os.open("/dev/net/tun", os.O_RDWR)
        fcntl.ioctl(tap, TUNSETIFF, struct.pack("16sH", b"eth0", IFF_TAP | IFF_NO_PI))
        subprocess.run(["/usr/sbin/ip", "link", "set", "dev", "eth0", "address", mac], check=True)

        while True:
            s = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
            try:
                s.connect((2, PORT))
                break
            except OSError:
                s.close()
                time.sleep(0.2)
        print(f"bromure-hv-net: eth0 ({mac}) bridged to the host", flush=True)

        def up():
            try:
                while True:
                    frame = os.read(tap, 65600)
                    s.sendall(struct.pack(">I", len(frame)) + frame)
            except OSError:
                os._exit(1)

        def recv_exact(n):
            buf = bytearray()
            while len(buf) < n:
                chunk = s.recv(n - len(buf))
                if not chunk:
                    raise OSError("the host closed the link")
                buf += chunk
            return bytes(buf)

        threading.Thread(target=up, daemon=True).start()
        try:
            while True:
                (n,) = struct.unpack(">I", recv_exact(4))
                os.write(tap, recv_exact(n))
        except OSError as e:
            print(f"bromure-hv-net: {e}; restarting", flush=True)
            os._exit(1)

        """#

    /// A bake's postinstall boot (InterimBake.runLivePostinstall): only
    /// what the steps need, then the steps, then off.
    static let postinstallTarget = #"""
        [Unit]
        Description=Bromure: the bake's postinstall (Hyper-V)
        Requires=basic.target bromure-hv-postinstall.service
        Wants=systemd-networkd.service systemd-resolved.service network-online.target
        After=basic.target
        AllowIsolate=yes

        """#

    static let postinstallUnit = #"""
        [Unit]
        Description=Bromure: the catalog's postinstall steps, in this image (Hyper-V)
        After=basic.target network-online.target systemd-resolved.service bromure-hv-shares.service
        Wants=network-online.target systemd-networkd-wait-online.service
        ConditionKernelCommandLine=bromure.postinstall
        [Service]
        Type=oneshot
        ExecStart=/bin/sh /run/bromure-hv/bromure-hv-postinstall.sh
        StandardOutput=tty
        StandardError=tty
        TTYPath=/dev/ttyS0
        TimeoutStartSec=infinity

        """#

    /// postinstall.sh in the running image (BROMURE_POSTINSTALL_LIVE: its
    /// root mounted a second time for the chroot), its output and markers on
    /// the console the host reads; the image's machine-id put back; off.
    static let postinstallScript = #"""
        #!/bin/sh
        exec > /dev/ttyS0 2>&1
        echo "bromure-hv: postinstall boot"
        # A root login's environment, as the installer's console has (a
        # service starts with none: the steps' installers read $HOME).
        export HOME=/root USER=root LOGNAME=root SHELL=/bin/sh TERM=dumb
        export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
        cd /root
        repo=http://dl-cdn.alpinelinux.org
        for arg in $(cat /proc/cmdline); do
            case "$arg" in bromure.repo=*) repo="${arg#bromure.repo=}" ;; esac
        done
        rc=0
        for t in setup postinstall; do
            mkdir -p /tmp/$t
            mountpoint -q /tmp/$t || mount --bind /run/bromure-hv/shares/$t /tmp/$t || rc=1
        done
        if [ $rc -ne 0 ]; then
            echo "SANDBOX_POSTINSTALL_FAILED: the setup or postinstall share isn't mounted"
        else
            i=0
            while [ $i -lt 90 ] && ! ip -4 -o addr show dev eth0 2>/dev/null | grep -q 'inet '; do sleep 1; i=$((i + 1)); done
            root=$(findmnt -no SOURCE /)
            dev=$(echo "$root" | sed 's/[0-9]*$//')
            setup_args=""
            for arg in $(cat /proc/cmdline); do
                case "$arg" in bromure.setup=*) setup_args=$(echo "${arg#bromure.setup=}" | tr ',' ' ') ;; esac
            done
            if [ -n "$setup_args" ]; then
                # A browser image bake (BrowserImageBake): this image is
                # the installer, and setup.sh builds the new image on the
                # disk that isn't this boot's root (its console markers,
                # SANDBOX_SETUP_DONE, are what the host waits for).
                target=""
                for d in /dev/sd?; do [ "$d" = "$dev" ] || { target=$d; break; }; done
                if [ -z "$target" ]; then
                    echo "SANDBOX_SETUP_FAILED: no target disk"
                    rc=1
                else
                    echo "bromure-hv: setup.sh $setup_args onto $target"
                    TARGET_DISK="$target" DEB_ARCH=amd64 ALPINE_REPO_BASE="$repo" sh /tmp/setup/setup.sh $setup_args
                    rc=$?
                    [ $rc -eq 0 ] || echo "SANDBOX_SETUP_FAILED: setup.sh exited $rc"
                fi
            else
                BROMURE_POSTINSTALL_LIVE=1 TARGET_DEV="$dev" ALPINE_REPO_BASE="$repo" sh /tmp/setup/postinstall.sh
                rc=$?
                [ $rc -eq 0 ] || echo "SANDBOX_POSTINSTALL_FAILED: postinstall.sh exited $rc"
            fi
            # The image's machine-id back, past the copy systemd mounted on
            # /etc/machine-id, and this boot's journal directory gone.
            if [ -e /run/bromure-hv/machine-id.orig ]; then
                mkdir -p /run/bromure-hv/root
                if mount "$root" /run/bromure-hv/root; then
                    now=$(cat /etc/machine-id 2>/dev/null)
                    cp /run/bromure-hv/machine-id.orig /run/bromure-hv/root/etc/machine-id
                    was=$(cat /run/bromure-hv/machine-id.orig)
                    if [ -n "$now" ] && [ "$now" != "$was" ]; then rm -rf "/run/bromure-hv/root/var/log/journal/$now"; fi
                    umount /run/bromure-hv/root
                fi
            fi
        fi
        sync
        echo "bromure-hv: postinstall finished ($rc); powering off"
        systemctl poweroff --force --force

        """#

    static let sharesHelper = #"""
        #!/usr/bin/python3 -s
        # Bromure's Windows server (Hyper-V): mounts the host's shares (HCS's
        # Plan9 server, 9P over a Hyper-V socket to the host's port 564) where
        # the image's fstab mounts its virtiofs ones. The tags attached are
        # on the kernel command line: bromure.p9=<tag>,<tag>,...
        import os, socket, subprocess, sys, time

        PORT = 564
        tags = []
        with open("/proc/cmdline") as f:
            for arg in f.read().split():
                if arg.startswith("bromure.p9="):
                    tags = [t for t in arg.split("=", 1)[1].split(",") if t]
        if not tags:
            sys.exit(0)
        for m in ("hv_sock", "9pnet_fd", "9p"):
            subprocess.run(["/usr/sbin/modprobe", m], check=False)

        where = {}
        with open("/etc/fstab") as f:
            for line in f:
                p = line.split()
                if len(p) >= 4 and not p[0].startswith("#") and p[2] == "virtiofs":
                    where[p[0]] = (p[1], "ro" in p[3].split(","))

        failed = 0
        for tag in tags:
            # A share the image doesn't mount (a bake's setup and
            # postinstall): under /run/bromure-hv/shares.
            mp, ro = where.get(tag, (f"/run/bromure-hv/shares/{tag}", False))
            os.makedirs(mp, exist_ok=True)
            sock, err = None, None
            for _ in range(100):
                s = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
                try:
                    s.connect((2, PORT))
                    sock = s
                    break
                except OSError as e:
                    err = e
                    s.close()
                    time.sleep(0.05)
            if sock is None:
                print(f"bromure-hv: share {tag}: can't reach the host's 9P server: {err}", flush=True)
                failed += 1
                continue
            fd = sock.fileno()
            opts = f"trans=fd,rfdno={fd},wfdno={fd},version=9p2000.L,msize=262144,aname={tag}"
            if ro:
                opts += ",ro"
            r = subprocess.run(["/usr/bin/mount", "-t", "9p", "-o", opts, tag, mp], pass_fds=(fd,))
            sock.close()
            if r.returncode != 0:
                print(f"bromure-hv: share {tag}: mount on {mp} failed ({r.returncode})", flush=True)
                failed += 1
            else:
                print(f"bromure-hv: share {tag} on {mp}", flush=True)
        sys.exit(1 if failed else 0)

        """#

    /// A newc cpio writer.
    struct Cpio {
        private var data = Data()
        private var ino: UInt32 = 0x4242_0000

        mutating func directory(_ name: String) { entry(name, mode: 0o040755, body: Data()) }

        mutating func file(_ name: String, _ text: String, mode: UInt32) {
            entry(name, mode: 0o100000 | mode, body: Data(text.utf8))
        }

        private mutating func entry(_ name: String, mode: UInt32, body: Data) {
            ino += 1
            let fields: [UInt32] = [ino, mode, 0, 0, 1, 0, UInt32(body.count), 0, 0, 0, 0, UInt32(name.utf8.count + 1), 0]
            var h = "070701"
            for f in fields { h += String(format: "%08X", f) }
            data.append(Data(h.utf8))
            data.append(Data(name.utf8))
            data.append(0)
            pad()
            data.append(body)
            pad()
        }

        private mutating func pad() {
            if data.count % 4 != 0 { data.append(Data(count: 4 - data.count % 4)) }
        }

        mutating func finish() -> Data {
            entry("TRAILER!!!", mode: 0, body: Data())
            return data
        }
    }
}
