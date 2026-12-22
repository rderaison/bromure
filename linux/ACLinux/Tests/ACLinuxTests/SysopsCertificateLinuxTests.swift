import Foundation
import Testing
@testable import ACLinux

extension DaemonGlobalSuites {
    /// A Sysops console on a self-signed certificate naming another host, over
    /// real TLS: what a Linux server does with the login a client hands it
    /// (Daemon.sysopsRequest runs SysopsWorkspace.handle with no session of its
    /// own: each link opens a SysopsSession on PinnedHTTPS, pinned to its grant).
    /// As Tests/AgentCodingTests/SysopsCertificateTests.swift, but the workspace
    /// is in a ProfileStore: a Linux SysopsSession reads its egress policy there.
    @Suite("Sysops with a self-signed certificate, on a Linux server", .serialized) @MainActor
    struct SysopsCertificateLinuxTests {
        private static let console = #"""
        import http.server, json, ssl, sys
        class H(http.server.BaseHTTPRequestHandler):
            def log_message(self, *a): pass
            def do_POST(self):
                raw = self.rfile.read(int(self.headers.get("Content-Length", 0)))
                if self.path != "/mcp": return self.reply({})
                m = json.loads(raw); k = m["method"]; r = {}
                if k == "initialize": r = {"protocolVersion": "2025-06-18"}
                if k == "tools/list": r = {"tools": [{"name": n} for n in ["fleet_hosts", "fleet_run", "fleet_job", "fleet_job_hosts", "fleet_job_cancel", "fleet_jobs", "fleet_access"]]}
                if k == "tools/call": r = {"content": [{"type": "text", "text": json.dumps({"enabled": True, "groups": [{"name": "lab", "hosts": 1, "operations": ["check"]}]})}]}
                self.reply({"jsonrpc": "2.0", "id": m.get("id"), "result": r})
            def reply(self, o):
                b = json.dumps(o).encode()
                self.send_response(200); self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
        s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
        c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); c.load_cert_chain(sys.argv[1], sys.argv[2])
        s.socket = c.wrap_socket(s.socket, server_side=True)
        print(s.server_address[1], flush=True)
        s.serve_forever()
        """#

        private static func launch(_ args: [String], in dir: URL, output: Pipe? = nil) throws -> Process {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            p.arguments = args
            p.currentDirectoryURL = dir
            p.standardOutput = output ?? FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            return p
        }

        @Test("The approved certificate is taken whatever it names; one only the client trusts too; any other is refused, and said")
        func certificates() async throws {
            let dir = testTemp.appendingPathComponent("sysops-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let made = try Self.launch(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", "k.pem", "-out", "c.pem",
                                        "-days", "2", "-subj", "/CN=console.internal"], in: dir)
            made.waitUntilExit()
            try #require(made.terminationStatus == 0)
            try Self.console.write(to: dir.appendingPathComponent("s.py"), atomically: true, encoding: .utf8)
            let out = Pipe()
            let server = try Self.launch(["python3", "s.py", "c.pem", "k.pem"], in: dir, output: out)
            // SIGKILL: a child of Foundation's Process here has SIGTERM blocked.
            defer { kill(server.processIdentifier, SIGKILL) }
            let line = String(decoding: out.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let port = try #require(Int(line))
            let pem = try String(contentsOf: dir.appendingPathComponent("c.pem"), encoding: .utf8)
            let der = try #require(Data(base64Encoded: pem.split(separator: "\n").filter { !$0.hasPrefix("-") }.joined()))
            let leaf = TrustedUpstreamCertificate.fingerprint(ofDER: der), other = String(repeating: "ab", count: 32)

            let prior = ProfileStore.defaultRootDir
            ProfileStore.defaultRootDir = dir.appendingPathComponent("profiles", isDirectory: true)
            defer { ProfileStore.defaultRootDir = prior }
            // A single-user server: its console may be on this machine (a
            // multi-user one refuses loopback, as it should).
            SysopsSession.configure(multiUser: false)
            defer { SysopsSession.configure(multiUser: true) }
            let target = try ProfileStore().save(Profile(name: "remote", tool: .claude, authMode: .subscription, apiKey: nil)), id = target.id
            var vault: [UUID: Data] = [:]
            let logins = SysopsLogins(vault: .init(read: { vault[$0] }, write: { vault[$0] = $1 }))
            let base = "https://127.0.0.1:\(port)"
            func connect(pin: String?, seen: String?) async throws -> (Int, [String: Any]) {
                let state = MCPOAuthState(clientID: "c", authorizationEndpoint: "", tokenEndpoint: base + "/oauth/token",
                                          accessToken: "a", refreshToken: "r")
                let grant = SysopsGrant(workspace: id, endpoint: try SysopsLink.endpoint(for: base), fingerprint: pin, state: state)
                var body: [String: Any] = ["workspace": id.uuidString, "action": "connect", "remember": true,
                                           "grant": try JSONEncoder().encode(grant).base64EncodedString()]
                body["seen"] = seen
                return await SysopsWorkspace.handle(body, profile: { $0 == id ? target : nil }, bind: { _ in }, logins: logins)
            }
            for (pin, seen) in [(leaf, nil), (nil, leaf)] as [(String?, String?)] {
                let r = try await connect(pin: pin, seen: seen)
                #expect(r.0 == 200 && r.1["connected"] as? Bool == true, "\(r)")
                print("sysops-case pin=\(pin == nil ? "none" : "right") seen=\(seen == nil ? "none" : "right") -> \(r.0) connected=\(r.1["connected"] ?? "-")")
                // Kept with the login: a restart trusts it again.
                let saved = try JSONDecoder().decode(SysopsGrant.self, from: try #require(vault[id]))
                #expect(saved.fingerprint == leaf)
                try logins.forget(id)
            }
            for (pin, seen, says) in [(nil, nil, "doesn’t trust"), (other, nil, "isn’t the one"), (nil, other, "isn’t the one"), (other, leaf, "isn’t the one")] as [(String?, String?, String)] {
                let r = try await connect(pin: pin, seen: seen)
                #expect(r.0 == 502 && (r.1["error"] as? String)?.contains(says) == true, "\(r)")
                print("sysops-case pin=\(pin == nil ? "none" : pin == leaf ? "right" : "wrong") seen=\(seen == nil ? "none" : seen == leaf ? "right" : "wrong") -> \(r.0) \(r.1["error"] ?? "")")
                #expect(SysopsLink.connections[id] == nil && vault[id] == nil)
            }
            kill(server.processIdentifier, SIGKILL); server.waitUntilExit()
            let gone = try await connect(pin: leaf, seen: nil)
            #expect(gone.0 == 502 && (gone.1["error"] as? String)?.contains("can’t reach 127.0.0.1") == true, "\(gone)")
            print("sysops-case console down -> \(gone.0) \(gone.1["error"] ?? "")")
        }
    }
}
