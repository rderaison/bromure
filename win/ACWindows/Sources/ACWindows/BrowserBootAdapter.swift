import Foundation

/// What the browser image needs under Hyper-V beyond HyperVBootAdapter
/// (shares, NIC, vsock): its keyboard and wheel. VZ gives a macOS guest a
/// USB keyboard; an HCS VM's synthetic keyboard is reachable only through
/// vmconnect, so the session window sends keys and wheel motion over vsock
/// port 5822 to an agent that types them on a uinput device. (The pointer
/// is pointer-agent.py's, on 5821, as macOS's custom-GPU path.)
///
/// It rides in the same appended initrd archive: HyperVBootAdapter's
/// init-bottom script installs every unit under /bromure-hv/units into the
/// booted system.
// @port-skip linux-only: windows-only: the browser guest's input under Hyper-V
public enum BrowserBootAdapter {
    static let inputPort: UInt32 = 5822

    /// The archive appended after HyperVBootAdapter's.
    static let archive: Data = {
        var c = HyperVBootAdapter.Cpio()
        c.directory("bromure-hv")
        c.directory("bromure-hv/units")
        c.file("bromure-hv/units/bromure-hv-input.service", inputUnit, mode: 0o644)
        c.file("bromure-hv/bromure-hv-input.py", inputAgent, mode: 0o755)
        c.file("bromure-hv/units/bromure-hv-spice.service", spiceUnit, mode: 0o644)
        c.file("bromure-hv/bromure-hv-spice.py", spiceBridge, mode: 0o755)
        return c.finish()
    }()

    /// The image's initrd with both adapters appended, at `dest`.
    public static func initrd(original: String, dest: String) throws -> String {
        let fm = FileManager.default
        func mtime(_ p: String) -> Date? { (try? fm.attributesOfItem(atPath: p))?[.modificationDate] as? Date }
        let base = try HyperVBootAdapter.initrd(original: original, dest: dest + ".hv")
        if let d = mtime(dest), let o = mtime(base), d >= o,
           let existing = try? Data(contentsOf: URL(fileURLWithPath: dest)), existing.suffix(archive.count) == archive {
            return dest
        }
        var data = try Data(contentsOf: URL(fileURLWithPath: base))
        if data.count % 4 != 0 { data.append(Data(count: 4 - data.count % 4)) }
        data.append(archive)
        let tmp = dest + ".tmp"
        try data.write(to: URL(fileURLWithPath: tmp))
        try? fm.removeItem(atPath: dest)
        try fm.moveItem(atPath: tmp, toPath: dest)
        return dest
    }

    static let spicePort: UInt32 = 5823

    static let spiceUnit = #"""
        [Unit]
        Description=Bromure: the SPICE agent's port, relayed to the host (Hyper-V)
        Before=spice-vdagentd.service spice-vdagentd.socket
        [Service]
        Type=simple
        ExecStart=/usr/bin/python3 -s /run/bromure-hv/bromure-hv-spice.py
        Restart=always
        RestartSec=1
        [Install]
        WantedBy=multi-user.target

        """#

    /// VZ gives the macOS guest a virtio-console port named
    /// com.redhat.spice.0 for spice-vdagentd (clipboard sharing); Hyper-V
    /// has none. This gives the daemon a pty in its place and relays it to
    /// the host's SPICE agent client over vsock port 5823 (the host dials
    /// in; one connection at a time).
    static let spiceBridge = #"""
        #!/usr/bin/python3 -s
        import os, pty, select, socket, subprocess, sys, tty

        PORT = 5823
        LINK = "/dev/virtio-ports/com.redhat.spice.0"

        def log(m):
            print("bromure-hv-spice: " + m, file=sys.stderr, flush=True)

        master, slave = pty.openpty()
        tty.setraw(slave)
        tty.setraw(master)
        os.makedirs("/dev/virtio-ports", exist_ok=True)
        try:
            os.unlink(LINK)
        except FileNotFoundError:
            pass
        os.symlink(os.ttyname(slave), LINK)
        os.chmod(os.ttyname(slave), 0o600)
        subprocess.run(["/usr/bin/systemctl", "restart", "spice-vdagentd.service"], check=False)

        srv = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
        srv.bind((socket.VMADDR_CID_ANY, PORT))
        srv.listen(1)
        log(f"{LINK} relayed on vsock :{PORT}")
        while True:
            conn, _ = srv.accept()
            log("host connected")
            try:
                while True:
                    r, _, _ = select.select([master, conn], [], [])
                    if master in r:
                        data = os.read(master, 65536)
                        if data:
                            conn.sendall(data)
                    if conn in r:
                        data = conn.recv(65536)
                        if not data:
                            break
                        os.write(master, data)
            except OSError as e:
                log(f"connection ended: {e}")
            finally:
                conn.close()

        """#

    static let inputUnit = #"""
        [Unit]
        Description=Bromure: keyboard and wheel from the host (Hyper-V)
        After=systemd-modules-load.service
        [Service]
        Type=simple
        ExecStart=/usr/bin/python3 -s /run/bromure-hv/bromure-hv-input.py
        Restart=always
        RestartSec=1
        [Install]
        WantedBy=multi-user.target

        """#

    /// The protocol, one ASCII line per event (at most 64 bytes):
    ///   `d <code>` / `u <code>`  key down / up (Linux evdev key code, 1..767)
    ///   `w <dy> <dx>`            wheel, in 1/120 notches (hi-res), positive up / right
    ///   `r`                      release every held key
    /// Anything else closes the connection; held keys are released on every
    /// disconnect.
    static let inputAgent = #"""
        #!/usr/bin/python3 -s
        import fcntl, os, socket, struct, subprocess, sys

        PORT = 5822
        UI_SET_EVBIT, UI_SET_KEYBIT, UI_SET_RELBIT = 0x40045564, 0x40045565, 0x40045566
        UI_DEV_SETUP, UI_DEV_CREATE = 0x405C5503, 0x5501
        EV_SYN, EV_KEY, EV_REL, EV_REP = 0, 1, 2, 20
        REL_HWHEEL, REL_WHEEL, REL_WHEEL_HI_RES, REL_HWHEEL_HI_RES = 6, 8, 11, 12
        EVENT = struct.Struct("<qqHHi")
        MAX_KEY = 767

        def log(m):
            print("bromure-hv-input: " + m, file=sys.stderr, flush=True)

        subprocess.run(["/usr/sbin/modprobe", "uinput"], check=False)
        fd = os.open("/dev/uinput", os.O_WRONLY | os.O_CLOEXEC)
        for t in (EV_SYN, EV_KEY, EV_REL, EV_REP):
            fcntl.ioctl(fd, UI_SET_EVBIT, t)
        for k in range(1, MAX_KEY + 1):
            fcntl.ioctl(fd, UI_SET_KEYBIT, k)
        for r in (REL_HWHEEL, REL_WHEEL, REL_WHEEL_HI_RES, REL_HWHEEL_HI_RES):
            fcntl.ioctl(fd, UI_SET_RELBIT, r)
        fcntl.ioctl(fd, UI_DEV_SETUP, struct.pack("<HHHH80sI", 6, 0x1D6B, 0x0107, 1, b"Bromure Keyboard", 0))
        fcntl.ioctl(fd, UI_DEV_CREATE)

        held = set()
        acc = [0, 0]

        def emit(events):
            data = b"".join(EVENT.pack(0, 0, t, c, v) for t, c, v in events) + EVENT.pack(0, 0, EV_SYN, 0, 0)
            os.write(fd, data)

        def release():
            if held:
                emit([(EV_KEY, k, 0) for k in sorted(held)])
                held.clear()

        def handle(line):
            p = line.split()
            if not p or len(line) > 64:
                raise ValueError("bad line")
            if p[0] in ("d", "u") and len(p) == 2:
                k = int(p[1])
                if not 1 <= k <= MAX_KEY:
                    raise ValueError("bad key")
                down = p[0] == "d"
                if down:
                    held.add(k)
                else:
                    held.discard(k)
                emit([(EV_KEY, k, 1 if down else 0)])
            elif p[0] == "w" and len(p) == 3:
                dy, dx = int(p[1]), int(p[2])
                if abs(dy) > 120000 or abs(dx) > 120000:
                    raise ValueError("bad wheel")
                ev = []
                if dy:
                    acc[0] += dy
                    ev.append((EV_REL, REL_WHEEL_HI_RES, dy))
                    n = int(acc[0] / 120)
                    if n:
                        acc[0] -= n * 120
                        ev.append((EV_REL, REL_WHEEL, n))
                if dx:
                    acc[1] += dx
                    ev.append((EV_REL, REL_HWHEEL_HI_RES, dx))
                    n = int(acc[1] / 120)
                    if n:
                        acc[1] -= n * 120
                        ev.append((EV_REL, REL_HWHEEL, n))
                if ev:
                    emit(ev)
            elif p[0] == "r" and len(p) == 1:
                release()
            elif p[0] == "p" and len(p) == 1:
                # A clean power-off (a kept profile's window closing): the
                # browser writes its files, its disk is unmounted.
                # Squid would hold the shutdown up for its shutdown_lifetime
                # (30 s); it keeps nothing (as macOS's GPU browser does it).
                # resilient-launch.sh would start it again: the launchers go
                # first (what they run stays, for systemd to stop).
                log("power off asked by the host")
                subprocess.Popen(["/bin/sh", "-c", "pkill -9 -f [r]esilient-launch.sh; pkill -9 -x squid; "
                                  "exec /usr/bin/systemctl poweroff"])
            else:
                raise ValueError("bad command")

        srv = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
        srv.bind((socket.VMADDR_CID_ANY, PORT))
        srv.listen(1)
        log(f"listening on vsock :{PORT}")
        while True:
            conn, addr = srv.accept()
            with conn:
                buf = b""
                try:
                    while True:
                        chunk = conn.recv(4096)
                        if not chunk:
                            break
                        buf += chunk
                        while b"\n" in buf:
                            line, buf = buf.split(b"\n", 1)
                            handle(line.decode("ascii"))
                        if len(buf) > 64:
                            raise ValueError("line too long")
                except (ValueError, UnicodeError, OSError) as e:
                    log(f"connection closed: {type(e).__name__}")
                finally:
                    release()
                    acc[0] = acc[1] = 0

        """#
}
