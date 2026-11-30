import Foundation
import Testing

/// Finding CWE-863: "Exited peer PID bypasses sandbox control-socket
/// authorization". A sandboxed process could connect to the supervisor's
/// socket, fork a child that inherits the connection, and exit. SO_PEERCRED
/// still named the connector, whose `/proc/<pid>/cgroup` was gone, and the
/// check denied only a cgroup it could read and match -- so the child got
/// `apt_install` (as root), `poweroff` and the rest. Now the peer is refused
/// unless it is alive (SO_PEERPIDFD), its cgroup reads, and that cgroup is
/// agentd's. The guest suite's section 10 does the real hand-on.
@Suite("Sandbox: the control socket serves only a live agentd")
struct SandboxControlPeerTests {
    private static let vmSetup = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/AgentCoding/Resources/vm-setup")
    private static var runnable: Bool { FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") }

    /// sandboxd loaded as a module, with a supervisor whose sandbox cgroup is
    /// SANDBOX and agentd's unit cgroup AGENTD; `cgroups` stands in for /proc.
    private func run(_ script: String) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.currentDirectoryURL = Self.vmSetup
        p.environment = ["PATH": "/usr/bin:/bin"]
        p.arguments = ["-I", "-c", """
            import errno, importlib.machinery, importlib.util, json, os, sys, types
            os.uname = lambda: types.SimpleNamespace(sysname='Linux', nodename='t', release='6.8', version='', machine='aarch64')
            sys.path.insert(0, os.getcwd())
            ld = importlib.machinery.SourceFileLoader('sandboxd', 'bromure-sandboxd')
            m = importlib.util.module_from_spec(importlib.util.spec_from_loader('sandboxd', ld)); ld.exec_module(m)
            m.log = lambda *a: None
            SANDBOX = '/system.slice/bromure-sandboxd.service/bromure-sandbox'
            AGENTD = '/system.slice/bromure-agentd.service'
            cgroups = {}
            m.peer_cgroup_path = lambda pid: cgroups.get(pid)
            m.unit_cgroup = lambda unit: AGENTD if unit == 'bromure-agentd.service' else None
            dead = set()
            real_pidfd_alive = m.pidfd_alive
            m.pidfd_alive = lambda fd: fd not in dead
            sup = m.Supervisor.__new__(m.Supervisor)
            sup.plan = types.SimpleNamespace(owner_uid=1000, sandbox_cgroup=SANDBOX)
            sup.status = {'warnings': []}
            sup.publish = lambda: None
            sup.live_agentd_pid = lambda: None
            def refused(pid, pidfd=50, uid=1000):
                return sup.peer_refusal(pid, uid, pidfd) is not None
            """ + "\n" + script]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    @Test("a connector that exited, or whose cgroup can't be read, is refused",
          .enabled(if: SandboxControlPeerTests.runnable))
    func exitedPeer() throws {
        let out = try run("""
            # The hand-on: the connector is gone, so /proc has no cgroup for it.
            print('UNREADABLE', refused(4242))
            # The kernel says so outright (SO_PEERPIDFD on an exited peer).
            cgroups[4243] = AGENTD
            print('GONE', refused(4243, pidfd=m.PEER_GONE))
            # Its pid was recycled by one of agentd's: the cgroup reads as
            # agentd's, but the pidfd -- the connector's -- is dead.
            cgroups[4244] = AGENTD; dead.add(51)
            print('RECYCLED', refused(4244, pidfd=51))
            """)
        #expect(out.contains("UNREADABLE True"), Comment(rawValue: out))
        #expect(out.contains("GONE True"), Comment(rawValue: out))
        #expect(out.contains("RECYCLED True"), Comment(rawValue: out))
    }

    @Test("only agentd's cgroup is served: not the sandbox's, beneath it, or a third one",
          .enabled(if: SandboxControlPeerTests.runnable))
    func positiveIdentity() throws {
        let out = try run("""
            cgroups.update({1: AGENTD, 2: SANDBOX, 3: SANDBOX + '/nested', 4: '/system.slice/docker-abc.scope',
                            5: SANDBOX + '-lookalike'})
            print('AGENTD', refused(1))
            print('SANDBOX', refused(2), refused(3))
            print('OTHER', refused(4), refused(5))
            print('UID', refused(1, uid=0))
            # A kernel with no SO_PEERPIDFD (before 6.5): the cgroup checks still decide.
            print('NOPIDFD', refused(1, pidfd=None), refused(2, pidfd=None), refused(9, pidfd=None))
            # systemd doesn't know agentd's unit (the guest test suite's own
            # shell is its agentd): anything readable outside the sandbox.
            m.unit_cgroup = lambda unit: None
            sup2 = m.Supervisor.__new__(m.Supervisor); sup2.plan = sup.plan
            print('NOUNIT', sup2.peer_refusal(4, 1000, 50) is None, sup2.peer_refusal(2, 1000, 50) is not None,
                  sup2.peer_refusal(9, 1000, 50) is not None)
            """)
        #expect(out.contains("AGENTD False"), Comment(rawValue: out))
        #expect(out.contains("SANDBOX True True"), Comment(rawValue: out))
        #expect(out.contains("OTHER True True"), Comment(rawValue: out))
        #expect(out.contains("UID True"), Comment(rawValue: out))
        #expect(out.contains("NOPIDFD False True True"), Comment(rawValue: out))
        #expect(out.contains("NOUNIT True True True"), Comment(rawValue: out))
    }

    @Test("SO_PEERPIDFD: only ENOPROTOOPT is an old kernel; any other error is a peer that can't be pinned",
          .enabled(if: SandboxControlPeerTests.runnable))
    func peerPidfd() throws {
        let out = try run("""
            class Conn:
                def __init__(self, r): self.r = r
                def getsockopt(self, *a):
                    if isinstance(self.r, int): return self.r
                    raise self.r
            print('PIDFD', m.peer_pidfd(Conn(7)) == 7,
                  m.peer_pidfd(Conn(OSError(errno.ESRCH, 'gone'))) == m.PEER_GONE,
                  m.peer_pidfd(Conn(OSError(errno.ENOPROTOOPT, 'old kernel'))) is None)
            # Linux 6.8 on a connector that exited and was reaped: EINVAL, not
            # ESRCH. It used to read as "old kernel" and skip the pidfd check.
            print('REAPED', m.peer_pidfd(Conn(OSError(errno.EINVAL, 'reaped'))) == m.PEER_GONE,
                  m.peer_pidfd(Conn(OSError(errno.EBADF, 'other'))) == m.PEER_GONE,
                  m.peer_pidfd(Conn(-1)) == m.PEER_GONE)
            """)
        #expect(out.contains("PIDFD True True True"), Comment(rawValue: out))
        #expect(out.contains("REAPED True True True"), Comment(rawValue: out))
    }

    @Test("a reaped connector whose pid was recycled into agentd's cgroup is refused",
          .enabled(if: SandboxControlPeerTests.runnable))
    func reapedRecycledPeer() throws {
        let out = try run("""
            installs = []
            m.apt_install = lambda *a, **k: installs.append(a) or (0, '')
            m.peer_credentials = lambda conn: (4242, 1000, 1000)
            cgroups[4242] = AGENTD                 # the pid is a newcomer's now
            class Conn:
                sent = b''
                def settimeout(self, t): pass
                def getsockopt(self, *a): raise OSError(errno.EINVAL, 'reaped')
                def sendall(self, b): Conn.sent += b
                def recv(self, *a): raise AssertionError('read a request from a refused peer')
            def never(*a): raise AssertionError('read a request from a refused peer')
            m.socket.recv_fds = never
            sup.handle_control(Conn())
            reply = json.loads(Conn.sent.decode())
            print('RECYCLED', reply['ok'] is False, installs == [], 'pinned' in reply['reason'])
            """)
        #expect(out.contains("RECYCLED True True True"), Comment(rawValue: out))
    }

    @Test("pidfd_alive fails closed: an error is not proof of life",
          .enabled(if: SandboxControlPeerTests.runnable))
    func pidfdAliveFailsClosed() throws {
        let out = try run("""
            import signal
            def raises(e):
                def f(*a): raise e
                return f
            had = getattr(signal, 'pidfd_send_signal', None)
            signal.pidfd_send_signal = raises(ProcessLookupError())
            gone = real_pidfd_alive(5)
            signal.pidfd_send_signal = raises(OSError(errno.EPERM, 'odd'))
            odd = real_pidfd_alive(5)
            signal.pidfd_send_signal = lambda fd, sig: None
            live = real_pidfd_alive(5)
            # No pidfd_send_signal: poll the fd, readable once the process exited.
            del signal.pidfd_send_signal
            r, w = os.pipe()
            quiet = real_pidfd_alive(r)
            os.write(w, b'x')
            ready = real_pidfd_alive(r)
            if had: signal.pidfd_send_signal = had
            print('ALIVE', gone is False, odd is False, live is True, quiet is True, ready is False)
            """)
        #expect(out.contains("ALIVE True True True True True"), Comment(rawValue: out))
    }

    @Test("a handed-on connection asking for apt_install is refused before it's read",
          .enabled(if: SandboxControlPeerTests.runnable))
    func handOnNeverInstalls() throws {
        let out = try run("""
            installs = []
            m.apt_install = lambda *a, **k: installs.append(a) or (0, '')
            m.peer_credentials = lambda conn: (4242, 1000, 1000)     # the connector, exited
            class Conn:
                sent = b''; closed = []
                def settimeout(self, t): pass
                def getsockopt(self, *a): raise OSError(errno.ENOPROTOOPT, 'old kernel')
                def sendall(self, b): Conn.sent += b
                def recv(self, *a): raise AssertionError('read a request from a refused peer')
            m.socket.recv_fds = lambda *a: (b'{"op":"apt_install","packages":["curl"]}', [], 0, None)
            sup.handle_control(Conn())
            reply = json.loads(Conn.sent.decode())
            print('HANDON', reply['ok'] is False, installs == [], 'exited' in reply['reason'] or 'cgroup' in reply['reason'])
            # The same request from a live agentd goes through.
            cgroups[4242] = AGENTD
            Conn.sent = b''
            sup.handle_control(Conn())
            print('AGENTD', installs != [])
            """)
        #expect(out.contains("HANDON True True True"), Comment(rawValue: out))
        #expect(out.contains("AGENTD True"), Comment(rawValue: out))
    }
}
