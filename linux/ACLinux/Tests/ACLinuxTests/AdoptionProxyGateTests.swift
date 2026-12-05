import Foundation
import Glibc
import Testing
@testable import ACLinux

extension DaemonGlobalSuites {
    /// Finding (CWE-693): "Adopted Linux VMs lose HTTP interception when
    /// proxy initialization fails". A daemon whose proxy didn't load (its CA
    /// dir unusable) went on to take back running workspace VMs and attach
    /// them to the switch with no interception: their HTTP(S) left through
    /// passt uninspected. A launch already refused that; adoption now does too.
    @Suite("Re-adoption without the proxy", .serialized)
    struct AdoptionProxyGateTests {
        /// Firecracker's API as a running VM answers it: `{"state":"Running"}`
        /// for a GET, 204 for anything else (a shutdown's actions).
        static let fakeFirecracker = """
            #!/usr/bin/python3
            import os, socket, sys, threading
            path = sys.argv[sys.argv.index("--api-sock") + 1]
            s = socket.socket(socket.AF_UNIX); s.bind(path); s.listen(8)
            def serve(c):
                try:
                    data = c.recv(65536)
                    if data.startswith(b"GET"):
                        body = b'{"state":"Running","id":"x"}'
                        c.sendall(b"HTTP/1.1 200 OK\\r\\nContent-Type: application/json\\r\\nContent-Length: %d\\r\\n\\r\\n" % len(body) + body)
                    else:
                        c.sendall(b"HTTP/1.1 204 No Content\\r\\nContent-Length: 0\\r\\n\\r\\n")
                finally:
                    c.close()
            while True:
                c, _ = s.accept()
                threading.Thread(target=serve, args=(c,), daemon=True).start()
            """

        @Test("only a workspace's VM needs the proxy to be taken back")
        func refusal() {
            #expect(Daemon.adoptionRefusal(managed: false, proxyRunning: false)?.contains("intercepting proxy") == true)
            #expect(Daemon.adoptionRefusal(managed: false, proxyRunning: true) == nil)
            #expect(Daemon.adoptionRefusal(managed: true, proxyRunning: false) == nil,
                    "a sign-in VM or a cluster node has no workspace")
        }

        @Test("a restarted daemon without its proxy ends a running workspace VM instead of attaching it")
        func aWorkspaceVMIsNotTakenBackWithoutTheProxy() async throws {
            let prior = ProfileStore.defaultRootDir
            let dir = try shortTempDir()
            defer {
                ProfileStore.defaultRootDir = prior
                try? FileManager.default.removeItem(atPath: dir)
            }
            ProfileStore.defaultRootDir = URL(fileURLWithPath: dir + "/state/profiles", isDirectory: true)
            let standIn = dir + "/uplink-standin"
            try "#!/bin/sh\nexec cat >/dev/null\n".write(toFile: standIn, atomically: true, encoding: .utf8)
            chmod(standIn, 0o755)
            // The proxy's CA directory is a file: MitmProxy can't load.
            try FileManager.default.createDirectory(atPath: dir + "/state", withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try "not a CA".write(toFile: dir + "/state/mitm", atomically: true, encoding: .utf8)
            let config = DaemonConfig(stateDir: dir + "/state", runtimeDir: dir + "/run",
                                      imageDir: dir + "/image", agentdPath: dir + "/agentd.py")
            var made: Daemon?
            for attempt in 1...20 {
                do { made = try await Daemon.makeForTesting(config, uplink: standIn); break } catch {
                    guard "\(error)".contains("Text file busy"), attempt < 20 else { throw error }
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
            let d = try #require(made)
            #expect(await d.mitm == nil, "the proxy failed to load")

            // A workspace (its profile readable) whose VM was running.
            let p = try ProfileStore().save(Profile(name: "adopted", tool: .claude, authMode: .token))
            var rec = RepairMarksTests.stopped(p.id.uuidString.lowercased())
            rec.name = "adopted"
            #expect(!rec.managed)
            rec.state = .running
            // Its Firecracker: a stand-in answering the API as a running VM
            // does, so the old code got all the way to attaching it.
            try FileManager.default.createDirectory(atPath: dir + "/image", withIntermediateDirectories: true)
            try "console=ttyS0\n".write(toFile: dir + "/image/cmdline", atomically: true, encoding: .utf8)
            let run = dir + "/run/vms/" + rec.shortId
            try FileManager.default.createDirectory(atPath: run, withIntermediateDirectories: true)
            let fc = dir + "/fcbin/firecracker"
            try FileManager.default.createDirectory(atPath: dir + "/fcbin", withIntermediateDirectories: true)
            try Self.fakeFirecracker.write(toFile: fc, atomically: true, encoding: .utf8)
            chmod(fc, 0o755)
            let vm = try LeftoverRescueTests.Stub(fc, ["--id", "bromure-" + rec.shortId, "--api-sock", run + "/fc.sock"])
            for _ in 0..<50 where !FileManager.default.fileExists(atPath: run + "/fc.sock") { usleep(20_000) }
            rec.pid = vm.pid
            rec.pidStart = Daemon.processStartTime(vm.pid)
            try await d.registerForTesting(rec)
            #expect(await d.existingProfile(for: rec) != nil)
            // Its network, as the fd store hands it back.
            var pair: [Int32] = [0, 0]
            #expect(socketpair(AF_UNIX, Int32(SOCK_DGRAM.rawValue), 0, &pair) == 0)
            defer { close(pair[1]) }
            usleep(100_000)

            await d.adoptRunning(storedNet: ["net-" + rec.shortId: pair[0]])
            #expect(vm.gone(within: 0.5), "its Firecracker is ended, not left running unintercepted")
            #expect(await d.registry.find(rec.id)?.state == .stopped)
            #expect(await d.live[rec.id] == nil, "nothing attached to the switch")
            await d.shutdown()
        }
    }
}
