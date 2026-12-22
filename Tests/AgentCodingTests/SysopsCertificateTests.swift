import CryptoKit
import Foundation
import Testing
@testable import bromure_ac

/// A Sysops console on a self-signed certificate naming another host, over
/// real TLS: what the server does with the login a client hands it.
@Suite("Sysops with a self-signed certificate", .serialized) @MainActor
struct SysopsCertificateTests {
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
        defer { server.terminate() }
        var said = Data()
        while !said.contains(10), case let more = out.fileHandleForReading.availableData, !more.isEmpty { said += more }
        let line = String(decoding: said, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let port = try #require(Int(line))
        let pem = try String(contentsOf: dir.appendingPathComponent("c.pem"), encoding: .utf8)
        let der = try #require(Data(base64Encoded: pem.split(separator: "\n").filter { !$0.hasPrefix("-") }.joined()))
        let leaf = TrustedUpstreamCertificate.fingerprint(ofDER: der), other = String(repeating: "ab", count: 32)

        let target = Profile(name: "remote", tool: .claude, authMode: .subscription, apiKey: nil), id = target.id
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
            // As the client's window sends it: JSON, no key when there's nothing to say.
            #expect(body.keys.contains("seen") == (seen != nil) && JSONSerialization.isValidJSONObject(body))
            return await SysopsWorkspace.handle(body, profile: { $0 == id ? target : nil }, bind: { _ in }, logins: logins)
        }
        for (pin, seen) in [(leaf, nil), (nil, leaf)] as [(String?, String?)] {
            let r = try await connect(pin: pin, seen: seen)
            #expect(r.0 == 200 && r.1["connected"] as? Bool == true, "\(r)")
            // Kept with the login: a restart trusts it again.
            let saved = try JSONDecoder().decode(SysopsGrant.self, from: try #require(vault[id]))
            #expect(saved.fingerprint == leaf)
            try logins.forget(id)
        }
        for (pin, seen, says) in [(nil, nil, "doesn’t trust"), (other, nil, "isn’t the one"), (nil, other, "isn’t the one"), (other, leaf, "isn’t the one")] as [(String?, String?, String)] {
            let r = try await connect(pin: pin, seen: seen)
            #expect(r.0 == 502 && (r.1["error"] as? String)?.contains(says) == true, "\(r)")
            #expect(SysopsLink.connections[id] == nil && vault[id] == nil)
        }
        server.terminate(); server.waitUntilExit()
        let gone = try await connect(pin: leaf, seen: nil)
        #expect(gone.0 == 502 && (gone.1["error"] as? String)?.contains("can’t reach 127.0.0.1") == true, "\(gone)")
    }
}
