import Crypto
import _CryptoExtras
import Foundation
import Glibc
import NIOConcurrencyHelpers
import WinSDK

/// One workspace's own SSH agent, in the daemon's process (Linux: an
/// `ssh-agent -D -a <socket>` child, WorkspaceSSHAgent). Windows' OpenSSH
/// agent can't stand in: it is one service per machine, on one named pipe,
/// and it keeps added keys in the registry, where a workspace's keys would
/// outlive it. This one holds them in memory only, gone at `terminate()`.
///
/// Two doors to the same keys:
/// - `socketPath`, an AF_UNIX socket in the daemon's private runtime
///   directory, as Linux's agent's: what the MITM's host-agent client
///   connects to (HostAgentClient), unchanged;
/// - `pipePath`, a named pipe only this user (and SYSTEM) may open: what
///   `ssh-add.exe` talks to (Windows' OpenSSH reaches an agent only on a
///   pipe). ssh-add parses the key files and asks for passphrases, as on
///   Linux, and hands the agent the decoded key.
///
/// The agent protocol's parts ssh-add and ssh use (draft-miller-ssh-agent):
/// list, sign (Ed25519, ECDSA P-256/384/521, RSA with SHA-1, SHA-256 or
/// SHA-512), add, remove, remove all. Constrained adds (`ssh-add -c` or
/// `-t`, which the daemon never asks for), certificates, lock and
/// extensions are refused.
// @port-skip linux-only: windows-only: WorkspaceSSHAgent in process (Linux: ssh-agent)
final class WindowsSSHAgent: @unchecked Sendable {
    let socketPath: String
    let pipePath: String

    private struct Identity {
        let blob: [UInt8]
        var comment: [UInt8]
        let sign: ([UInt8], UInt32) throws -> [UInt8]
    }

    private let lock = NIOLock()
    private var identities: [Identity] = []
    private var stopped = false
    private var listener: Int32 = -1
    private var connections: Set<Int32> = []
    private var pipeHandles: Set<UInt> = []

    /// The pipe of the agent at a socket path (sshTool: ssh-add's SSH_AUTH_SOCK).
    private static let pipes = NIOLockedValueBox<[String: String]>([:])

    // @port-skip linux-only: windows-only: see WindowsSSHAgent
    static func pipe(forSocket path: String) -> String? { pipes.withLockedValue { $0[path] } }

    // @port-skip linux-only: windows-only: see WindowsSSHAgent
    init(directory: String, label: String) throws {
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let path = (directory as NSString).appendingPathComponent("bromure-ac-agent-\(getpid())-\(label).sock")
        try? FileManager.default.removeItem(atPath: path)
        socketPath = path
        // Unguessable, and ours: FILE_FLAG_FIRST_PIPE_INSTANCE fails on a
        // name another process took first.
        let nonce = (0..<8).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        pipePath = #"\\.\pipe\bromure-ac-agent-"# + "\(getpid())-\(label)-\(nonce)"

        let fd = Glibc.socket(Glibc.AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        guard fd >= 0 else { throw MachineError.io("socket", errno) }
        var addr = Glibc.sockaddr_un()
        addr.sun_family = sa_family_t(Glibc.AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            Glibc.close(fd)
            throw MachineError.socketPathTooLong(path)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { b in
            for (i, c) in bytes.enumerated() { b[i] = c }
            b[bytes.count] = 0
        }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: Glibc.sockaddr.self, capacity: 1) {
                Glibc.bind(fd, $0, socklen_t(MemoryLayout<Glibc.sockaddr_un>.size))
            }
        }
        guard bound == 0, Glibc.listen(fd, 16) == 0 else {
            let e = errno
            Glibc.close(fd)
            throw MachineError.io("bind \(path)", e)
        }
        listener = fd
        let first = try makePipeInstance(first: true)
        Self.pipes.withLockedValue { $0[path] = pipePath }

        let socketThread = Thread { [self] in acceptLoop(fd) }
        socketThread.name = "ssh-agent \(label) socket"
        socketThread.start()
        let pipeThread = Thread { [self] in pipeLoop(first) }
        pipeThread.name = "ssh-agent \(label) pipe"
        pipeThread.start()
    }

    /// Its process id, for the host-agent peer check: the daemon's own (a
    /// host-agent connection whose peer is the daemon is one of these).
    // @port-skip linux-only: windows-only: see WindowsSSHAgent
    var pid: Int32 { getpid() }

    // @port-skip linux-only: windows-only: see WindowsSSHAgent
    var exitStatus: Int32? { lock.withLock { stopped ? 0 : nil } }

    /// Its keys go, and both doors close.
    // @port-skip linux-only: windows-only: see WindowsSSHAgent
    func terminate() {
        let (fd, open, handles) = lock.withLock { () -> (Int32, Set<Int32>, Set<UInt>) in
            guard !stopped else { return (-1, [], []) }
            stopped = true
            identities.removeAll()
            defer { listener = -1; connections.removeAll(); pipeHandles.removeAll() }
            return (listener, connections, pipeHandles)
        }
        guard fd >= 0 else { return }
        Self.pipes.withLockedValue { $0[socketPath] = nil }
        Glibc.close(fd)
        for c in open { _ = Glibc.shutdown(c, Int32(SHUT_RDWR)) }
        for h in handles {
            let handle = HANDLE(bitPattern: h)
            CancelIoEx(handle, nil)
            DisconnectNamedPipe(handle)
        }
        // The pipe loop may be blocked in ConnectNamedPipe on an instance
        // made after the snapshot: a connection of our own wakes it.
        let wake = pipePath.withCString(encodedAs: UTF16.self) {
            CreateFileW($0, DWORD(GENERIC_READ), 0, nil, DWORD(OPEN_EXISTING), 0, nil)
        }
        if let wake, wake != INVALID_HANDLE_VALUE { CloseHandle(wake) }
        try? FileManager.default.removeItem(atPath: socketPath)
    }

    // MARK: the doors

    private func acceptLoop(_ fd: Int32) {
        while true {
            let c = Glibc.accept(fd, nil, nil)
            guard c >= 0 else {
                if lock.withLock({ stopped }) { return }
                usleep(50_000)
                continue
            }
            let admitted = lock.withLock { () -> Bool in
                guard !stopped else { return false }
                connections.insert(c)
                return true
            }
            guard admitted else { Glibc.close(c); return }
            Thread.detachNewThread { [self] in
                serve(read: { buf, n in Glibc.recv(c, buf, n, 0) }, write: { buf, n in Glibc.send(c, buf, n, 0) })
                lock.withLock { _ = connections.remove(c) }
                Glibc.close(c)
            }
        }
    }

    private func makePipeInstance(first: Bool) throws -> HANDLE {
        var sd: PSECURITY_DESCRIPTOR? = nil
        // This user and SYSTEM only, as the runtime directory.
        let sddl = "D:P(A;;GA;;;\(SecureDir.userSID))(A;;GA;;;SY)"
        let ok = sddl.withCString(encodedAs: UTF16.self) {
            ConvertStringSecurityDescriptorToSecurityDescriptorW($0, DWORD(SDDL_REVISION_1), &sd, nil)
        }
        guard ok, let sd else { throw MachineError.io("pipe security descriptor", EACCES) }
        defer { LocalFree(sd) }
        var sa = SECURITY_ATTRIBUTES(nLength: DWORD(MemoryLayout<SECURITY_ATTRIBUTES>.size),
                                     lpSecurityDescriptor: sd, bInheritHandle: false)
        var openMode = DWORD(PIPE_ACCESS_DUPLEX)
        if first { openMode |= DWORD(FILE_FLAG_FIRST_PIPE_INSTANCE) }
        let pipeMode = DWORD(PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS)
        let h = pipePath.withCString(encodedAs: UTF16.self) {
            CreateNamedPipeW($0, openMode, pipeMode, DWORD(PIPE_UNLIMITED_INSTANCES), 65536, 65536, 0, &sa)
        }
        guard let h, h != INVALID_HANDLE_VALUE else { throw MachineError.io("CreateNamedPipe \(pipePath)", EIO) }
        return h
    }

    private func pipeLoop(_ firstInstance: HANDLE) {
        var next: HANDLE? = firstInstance
        while let h = next {
            let tracked = lock.withLock { () -> Bool in
                guard !stopped else { return false }
                pipeHandles.insert(UInt(bitPattern: h))
                return true
            }
            guard tracked else { CloseHandle(h); return }
            let connected = ConnectNamedPipe(h, nil) || GetLastError() == DWORD(ERROR_PIPE_CONNECTED)
            if lock.withLock({ stopped }) {
                lock.withLock { _ = pipeHandles.remove(UInt(bitPattern: h)) }
                CloseHandle(h)
                return
            }
            if connected {
                let handle = UInt(bitPattern: h)
                Thread.detachNewThread { [self] in
                    let h = HANDLE(bitPattern: handle)
                    serve(read: { buf, n in
                        var got: DWORD = 0
                        return ReadFile(h, buf, DWORD(n), &got, nil) ? Int(got) : -1
                    }, write: { buf, n in
                        var put: DWORD = 0
                        return WriteFile(h, buf, DWORD(n), &put, nil) ? Int(put) : -1
                    })
                    FlushFileBuffers(h)
                    DisconnectNamedPipe(h)
                    lock.withLock { _ = pipeHandles.remove(handle) }
                    CloseHandle(h)
                }
            } else {
                lock.withLock { _ = pipeHandles.remove(UInt(bitPattern: h)) }
                CloseHandle(h)
            }
            next = try? makePipeInstance(first: false)
            if next == nil { usleep(100_000); next = try? makePipeInstance(first: false) }
        }
    }

    /// Requests until the peer goes: each a 4-byte big-endian length, then
    /// the message; at most 256 KiB, as ssh-agent's.
    private func serve(read: (UnsafeMutableRawPointer, Int) -> Int, write: (UnsafeRawPointer, Int) -> Int) {
        func readExactly(_ n: Int) -> [UInt8]? {
            var buf = [UInt8](repeating: 0, count: n)
            var got = 0
            while got < n {
                let r = buf.withUnsafeMutableBytes { read($0.baseAddress! + got, n - got) }
                if r <= 0 { return nil }
                got += r
            }
            return buf
        }
        while let head = readExactly(4) {
            let len = Int(UInt32(head[0]) << 24 | UInt32(head[1]) << 16 | UInt32(head[2]) << 8 | UInt32(head[3]))
            guard len > 0, len <= 256 * 1024, let msg = readExactly(len) else { return }
            let reply = handle(msg)
            let out = SSHWire.u32(UInt32(reply.count)) + reply
            var sent = 0
            while sent < out.count {
                let w = out.withUnsafeBytes { write($0.baseAddress! + sent, $0.count - sent) }
                if w <= 0 { return }
                sent += w
            }
        }
    }

    // MARK: the protocol

    private static let failure: [UInt8] = [5]
    private static let success: [UInt8] = [6]

    private func handle(_ msg: [UInt8]) -> [UInt8] {
        var r = SSHWire.Reader(msg)
        guard let type = r.u8() else { return Self.failure }
        switch type {
        case 11:  // REQUEST_IDENTITIES
            let ids = lock.withLock { identities }
            var out: [UInt8] = [12] + SSHWire.u32(UInt32(ids.count))
            for i in ids { out += SSHWire.string(i.blob) + SSHWire.string(i.comment) }
            return out
        case 13:  // SIGN_REQUEST
            guard let blob = r.string(), let data = r.string() else { return Self.failure }
            let flags = r.u32() ?? 0
            guard let id = lock.withLock({ identities.first { $0.blob == blob } }),
                  let sig = try? id.sign(data, flags) else { return Self.failure }
            return [14] + SSHWire.string(sig)
        case 17:  // ADD_IDENTITY (25, constrained, is refused)
            guard let id = Self.identity(&r), r.atEnd else { return Self.failure }
            return lock.withLock { () -> [UInt8] in
                guard !stopped else { return Self.failure }
                if let i = identities.firstIndex(where: { $0.blob == id.blob }) {
                    identities[i].comment = id.comment
                } else {
                    identities.append(id)
                }
                return Self.success
            }
        case 18:  // REMOVE_IDENTITY
            guard let blob = r.string() else { return Self.failure }
            return lock.withLock {
                guard let i = identities.firstIndex(where: { $0.blob == blob }) else { return Self.failure }
                identities.remove(at: i)
                return Self.success
            }
        case 19, 9:  // REMOVE_ALL_IDENTITIES (and its SSH-1 twin)
            lock.withLock { identities.removeAll() }
            return Self.success
        default:
            return Self.failure
        }
    }

    /// A key from ADD_IDENTITY's body: its type, its fields, its comment.
    private static func identity(_ r: inout SSHWire.Reader) -> Identity? {
        guard let typeBytes = r.string(), let type = String(bytes: typeBytes, encoding: .utf8) else { return nil }
        switch type {
        case "ssh-ed25519":
            guard let pub = r.string(), pub.count == 32, let priv = r.string(), priv.count == 64,
                  let comment = r.string(),
                  let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: priv[0..<32]),
                  Array(key.publicKey.rawRepresentation) == pub else { return nil }
            let blob = SSHWire.string(typeBytes) + SSHWire.string(pub)
            return Identity(blob: blob, comment: comment) { data, _ in
                SSHWire.string(typeBytes) + SSHWire.string(Array(try key.signature(for: data)))
            }
        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            guard let curve = r.string(), let q = r.string(), let d = r.mpint(), let comment = r.string() else { return nil }
            let blob = SSHWire.string(typeBytes) + SSHWire.string(curve) + SSHWire.string(q)
            func pad(_ n: Int) -> [UInt8]? { d.count <= n ? [UInt8](repeating: 0, count: n - d.count) + d : nil }
            func signature(_ raw: [UInt8]) -> [UInt8] {
                let half = raw.count / 2
                return SSHWire.string(typeBytes)
                    + SSHWire.string(SSHWire.mpint(Array(raw[..<half])) + SSHWire.mpint(Array(raw[half...])))
            }
            switch type {
            case "ecdsa-sha2-nistp256":
                guard let s = pad(32), let key = try? P256.Signing.PrivateKey(rawRepresentation: s),
                      Array(key.publicKey.x963Representation) == q else { return nil }
                return Identity(blob: blob, comment: comment) { data, _ in
                    signature(Array(try key.signature(for: data).rawRepresentation))
                }
            case "ecdsa-sha2-nistp384":
                guard let s = pad(48), let key = try? P384.Signing.PrivateKey(rawRepresentation: s),
                      Array(key.publicKey.x963Representation) == q else { return nil }
                return Identity(blob: blob, comment: comment) { data, _ in
                    signature(Array(try key.signature(for: data).rawRepresentation))
                }
            default:
                guard let s = pad(66), let key = try? P521.Signing.PrivateKey(rawRepresentation: s),
                      Array(key.publicKey.x963Representation) == q else { return nil }
                return Identity(blob: blob, comment: comment) { data, _ in
                    signature(Array(try key.signature(for: data).rawRepresentation))
                }
            }
        case "ssh-rsa":
            guard let n = r.mpint(), let e = r.mpint(), let d = r.mpint(), r.mpint() != nil /* iqmp */,
                  let p = r.mpint(), let q = r.mpint(), let comment = r.string(),
                  let key = try? _RSA.Signing.PrivateKey(n: n, e: e, d: d, p: p, q: q) else { return nil }
            let blob = SSHWire.string(typeBytes) + SSHWire.string(SSHWire.mpint(e)) + SSHWire.string(SSHWire.mpint(n))
            return Identity(blob: blob, comment: comment) { data, flags in
                // SSH_AGENT_RSA_SHA2_512 (4), SSH_AGENT_RSA_SHA2_256 (2), else SHA-1.
                let (name, sig): (String, _RSA.Signing.RSASignature)
                if flags & 4 != 0 {
                    (name, sig) = ("rsa-sha2-512", try key.signature(for: SHA512.hash(data: data), padding: .insecurePKCS1v1_5))
                } else if flags & 2 != 0 {
                    (name, sig) = ("rsa-sha2-256", try key.signature(for: SHA256.hash(data: data), padding: .insecurePKCS1v1_5))
                } else {
                    (name, sig) = ("ssh-rsa", try key.signature(for: Insecure.SHA1.hash(data: data), padding: .insecurePKCS1v1_5))
                }
                return SSHWire.string(Array(name.utf8)) + SSHWire.string(Array(sig.rawRepresentation))
            }
        default:
            return nil
        }
    }
}

/// The SSH wire encoding's pieces (RFC 4251 §5).
// @port-skip linux-only: windows-only: see WindowsSSHAgent
enum SSHWire {
    struct Reader {
        private let bytes: [UInt8]
        private var at = 0
        init(_ bytes: [UInt8]) { self.bytes = bytes }
        var atEnd: Bool { at == bytes.count }
        mutating func u8() -> UInt8? {
            guard at < bytes.count else { return nil }
            defer { at += 1 }
            return bytes[at]
        }
        mutating func u32() -> UInt32? {
            guard bytes.count - at >= 4 else { return nil }
            defer { at += 4 }
            return UInt32(bytes[at]) << 24 | UInt32(bytes[at + 1]) << 16 | UInt32(bytes[at + 2]) << 8 | UInt32(bytes[at + 3])
        }
        mutating func string() -> [UInt8]? {
            guard let n = u32(), bytes.count - at >= Int(n) else { return nil }
            defer { at += Int(n) }
            return Array(bytes[at..<at + Int(n)])
        }
        /// A non-negative mpint's magnitude, without leading zeros.
        mutating func mpint() -> [UInt8]? {
            guard let s = string() else { return nil }
            if let first = s.first, first & 0x80 != 0 { return nil }
            return Array(s.drop { $0 == 0 })
        }
    }

    static func u32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
    static func string(_ b: [UInt8]) -> [UInt8] { u32(UInt32(b.count)) + b }
    /// A non-negative integer from its big-endian magnitude.
    static func mpint(_ magnitude: [UInt8]) -> [UInt8] {
        let m = Array(magnitude.drop { $0 == 0 })
        return string(m.first.map { $0 & 0x80 != 0 } == true ? [0] + m : m)
    }
}

extension WindowsSSHAgent {
    /// Nothing to reap: an agent in the daemon's process ends with it (and
    /// its socket's name carries a pid no later daemon reuses for its own).
    // @port-skip linux-only: windows-only: see WindowsSSHAgent
    static func reapOrphansOfGoneDaemons() {}
}
