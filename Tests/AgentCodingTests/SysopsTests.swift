import Foundation
import Security
import Testing
@testable import bromure_ac

private final class SysopsFixture: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    nonisolated(unsafe) static var posts: [String] = []
    // The recorded console run is optional. Replay only MCP methods in memory,
    // never recorded HTTP URLs, tokens or browser credentials.
    nonisolated(unsafe) static var replay: [[String: Any]] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = stream.read(&buf, maxLength: buf.count)
                if n <= 0 { break }
                body.append(contentsOf: buf.prefix(n))
            }
        }
        let base = "https://lab.invalid"
        var obj: [String: Any] = [:]
        var status = 200
        switch url.path {
        case "/.well-known/oauth-authorization-server":
            obj = ["authorization_endpoint": base + "/oauth/authorize",
                   "registration_endpoint": base + "/oauth/register",
                   "token_endpoint": base + "/oauth/token"]
        case "/oauth/register":
            let registration = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
            #expect(registration?["client_name"] as? String == "Bromure Agentic Coding")
            obj = ["client_id": "lab-client"]
        case "/oauth/token":
            obj = ["access_token": "fixture-access", "refresh_token": "rotated", "expires_in": 3600]
            Self.lock.withLock { Self.posts.append("token") }
        case "/mcp":
            guard request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-access",
                  let msg = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let method = msg["method"] as? String else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            if method == "initialize" {
                let params = msg["params"] as? [String: Any]
                let info = params?["clientInfo"] as? [String: Any]
                #expect(info?["name"] as? String == "Bromure Agentic Coding")
            }
            if url.host == "replay.invalid" {
                let entry = Self.lock.withLock { Self.replay.isEmpty ? nil : Self.replay.removeFirst() }
                guard let entry, let original = entry["request"] as? [String: Any],
                      let input = original["body"] as? [String: Any],
                      input["method"] as? String == method,
                      let response = entry["response"] as? [String: Any],
                      let code = response["status"] as? Int else {
                    client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                    return
                }
                if method == "tools/call" {
                    #expect((msg["params"] as? NSDictionary) == (input["params"] as? NSDictionary))
                }
                obj = response["body"] as? [String: Any] ?? [:]
                obj["id"] = msg["id"]
                status = code
                break
            }
            var result: [String: Any] = [:]
            switch method {
            case "initialize": result = ["protocolVersion": "2025-06-18"]
            case "notifications/initialized": status = 202
            case "tools/list":
                let names = ["fleet_hosts", "fleet_run", "fleet_job", "fleet_job_hosts",
                             "fleet_job_cancel", "fleet_jobs", "fleet_access", "fleet_unexpected"]
                result = ["tools": names.map { ["name": $0] }]
            case "tools/call":
                let params = msg["params"] as! [String: Any]
                let args = params["arguments"] as! [String: Any]
                let name = params["name"] as! String
                Self.lock.withLock { Self.posts.append(name) }
                var text = "ok"
                if name == "fleet_access" {
                    text = #"{"enabled":true,"groups":[{"name":"lab","hosts":100000,"operations":["check"]}]}"#
                }
                if name == "fleet_run" {
                    #expect(args["group"] as? String == "lab")
                    #expect(args["selector"] as? String == "os:linux")
                    #expect(args["where"] as? [[String: String]] == [["local_user": "renaud"]])
                    text = #"{"job_id":"j1","matched":100000}"#
                }
                if args["cursor"] as? String == "large" { text = String(repeating: "a", count: 530000) }
                result = ["content": [["type": "text", "text": text]], "structuredContent": ["duplicate": true]]
            default: status = 400
            }
            obj = ["jsonrpc": "2.0", "id": msg["id"] ?? NSNull(), "result": result]
        default: status = 404
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if status != 202 { client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: obj)) }
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite(.serialized)
@MainActor
struct SysopsTests {
    // Sanitized Sysops lab transcript and sibling gzip, replayed without network I/O.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SYSOPS_DATA_LAB"] != nil))
    func replayDataLab() async throws {
        typealias Object = [String: Any]
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["SYSOPS_DATA_LAB"]))
        let data = try Data(contentsOf: root.appendingPathComponent("data-transcript.json"))
        let doc = try #require(JSONSerialization.jsonObject(with: data) as? Object)
        let entries = try #require(doc["entries"] as? [Object])
        let sample = try #require(doc["export"] as? Object)
        let exportID = try #require(sample["export_id"] as? String)
        func body(_ item: Object, _ key: String) -> Object {
            (item[key] as? Object)?["body"] as? Object ?? [:]
        }
        var trace = entries.filter {
            ($0["response"] as? Object)?["status"] as? Int == 200 && body($0, "response")["result"] != nil
        }
        try #require(trace.count >= 4)
        // Recording omits the notification and fleet discovery. Model a data-only grant.
        trace.insert(["request": ["body": ["method": "notifications/initialized"]],
                      "response": ["status": 202]], at: 1)
        let params: Object = ["name": "fleet_access", "arguments": Object()]
        let access: Object = ["content": [["type": "text", "text": #"{"enabled":false,"groups":[]}"#]]]
        trace.insert(["request": ["body": ["method": "tools/call", "params": params]],
                      "response": ["status": 200, "body": ["result": access]]], at: 4)
        SysopsFixture.lock.withLock { SysopsFixture.replay = trace }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SysopsFixture.self]
        let link = SysopsLink(endpoint: try SysopsLink.endpoint(for: "https://replay.invalid"),
                              state: MCPOAuthState(clientID: "fixture", authorizationEndpoint: "",
                                                   tokenEndpoint: "", accessToken: "fixture-access"),
                              session: URLSession(configuration: config))
        try await link.loadTools()
        let catalog = try #require(body(trace[3], "response")["result"] as? Object)
        let info = try #require(catalog["structuredContent"] as? Object)
        let grants = try #require(info["families"] as? [String: Bool])
        #expect(link.dataFamilies == grants.filter { $0.value }.keys.sorted())
        #expect(link.tools.contains { $0["name"] as? String == SysopsExport.name })
        var checked = false
        var errors = 0
        var tools = Set<String>()
        for item in trace.dropFirst(5) {
            let input = try #require(body(item, "request")["params"] as? Object)
            let name = try #require(input["name"] as? String)
            let result = try await link.call(name, try #require(input["arguments"] as? Object))
            let expected = try #require(body(item, "response")["result"] as? Object)
            #expect(result["content"] as? NSArray == expected["content"] as? NSArray)
            #expect(result["isError"] as? Bool == expected["isError"] as? Bool)
            tools.insert(name)
            if result["isError"] as? Bool == true { errors += 1 }
            guard name == "data_export_status", let status = expected["structuredContent"] as? Object,
                  status["export_id"] as? String == exportID, status["status"] as? String == "done" else { continue }
            let endpoint = try SysopsLink.endpoint(for: "https://sysops.example.test")
            let export = try SysopsExport(status: result, id: exportID, endpoint: endpoint)
            let gzip = try Data(contentsOf: root.appendingPathComponent("data-transcript.export.ndjson.gz"))
            #expect(export.size == gzip.count)
            let receipt = try await export.save(files: { _ in }, active: { true }) { gzip.subdata(in: $0) }
            #expect(receipt.contains(".ndjson.gz"))
            checked = true
        }
        #expect(checked && errors > 0 && tools.count == 5)
        #expect(SysopsFixture.lock.withLock { SysopsFixture.replay.isEmpty })
    }

    @Test func addresses() throws {
        for url in ["http://lab.invalid", "https://user@lab.invalid", "https://lab.invalid/proxy",
                    "https://lab.invalid?key=test", "https://lab.invalid#test", "https://lab.invalid:0"] {
            #expect(throws: SysopsLink.Failure.self) { try SysopsLink.endpoint(for: url) }
        }
        #expect(try SysopsLink.endpoint(for: " https://lab.invalid:8443/ ").absoluteString == "https://lab.invalid:8443/mcp")
    }

    @Test func grantSelection() throws {
        let groups = ["lab", "staging"].map { SysopsLink.Group(name: $0, hosts: 50, operations: ["check"]) }
        #expect(try SysopsLink.scoped([:], groups: groups)["group"] == nil)
        #expect(try SysopsLink.scoped(["group": "lab"], groups: groups)["group"] as? String == "lab")
        #expect(throws: SysopsLink.Failure.self) { try SysopsLink.scoped([:], groups: []) }
        #expect(throws: SysopsLink.Failure.self) { try SysopsLink.scoped(["group": NSNull()], groups: groups) }
        #expect(throws: SysopsLink.Failure.self) { try SysopsLink.scoped(["group": "unselected"], groups: groups) }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SYSOPS_LAB_TRACE"] != nil))
    func replayLabTrace() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["SYSOPS_LAB_TRACE"])
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let exchanges = try #require(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        let trace = exchanges.filter { item in
            let request = item["request"] as? [String: Any]
            let response = item["response"] as? [String: Any]
            return request?["path"] as? String == "/mcp" && [200, 202].contains(response?["status"] as? Int ?? 0)
        }
        SysopsFixture.lock.withLock { SysopsFixture.replay = trace }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SysopsFixture.self]
        let link = SysopsLink(endpoint: try SysopsLink.endpoint(for: "https://replay.invalid"),
                              state: MCPOAuthState(clientID: "fixture", authorizationEndpoint: "",
                                                   tokenEndpoint: "", accessToken: "fixture-access"),
                              session: URLSession(configuration: config))
        try await link.loadTools()
        #expect(link.groups.map(\.name).sorted() == ["db", "paris", "web"])
        var seen = Set<String>()
        // loadTools has consumed initialize, initialized, list and access.
        for exchange in trace.dropFirst(4) {
            let request = try #require(exchange["request"] as? [String: Any])
            let body = try #require(request["body"] as? [String: Any])
            let params = try #require(body["params"] as? [String: Any])
            let name = try #require(params["name"] as? String)
            let args = try #require(params["arguments"] as? [String: Any])
            let actual = try await link.call(name, args)
            let response = try #require(exchange["response"] as? [String: Any])
            let rpc = try #require(response["body"] as? [String: Any])
            let result = try #require(rpc["result"] as? [String: Any])
            #expect(actual["content"] as? NSArray == result["content"] as? NSArray)
            #expect(actual["isError"] as? Bool == result["isError"] as? Bool)
            seen.insert(name)
        }
        #expect(seen.count == 6)
        #expect(SysopsFixture.lock.withLock { SysopsFixture.replay.isEmpty })
    }

    @Test func browserAndVM() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SysopsFixture.self]
        let session = URLSession(configuration: config)
        let endpoint = try SysopsLink.endpoint(for: "https://lab.invalid")
        let broker = MCPOAuthBroker(session: session, fleetResource: endpoint) { url in
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
            func value(_ key: String) -> String { items.first { $0.name == key }?.value ?? "" }
            #expect(value("scope") == "fleet")
            #expect(value("resource") == endpoint.absoluteString)
            #expect(value("code_challenge_method") == "S256")
            let callback = URL(string: value("redirect_uri") + "?code=fixture&state=" + value("state"))!
            URLSession.shared.dataTask(with: callback).resume()
            return true
        }
        let grant = try await broker.authorizeServer(url: endpoint.absoluteString)
        let state = MCPOAuthState(clientID: grant.clientID, authorizationEndpoint: grant.authorizationEndpoint,
                                 tokenEndpoint: grant.tokenEndpoint, accessToken: grant.accessToken,
                                 refreshToken: grant.refreshToken, expiresAt: .distantPast)
        let link = SysopsLink(endpoint: endpoint, state: state, session: session)
        try await link.loadTools()
        #expect(link.tools.count == 7)
        let id = UUID()
        SysopsLink.connections[id] = link
        defer { SysopsLink.connections[id] = nil }
        let vm = KubeMCPServer(profileID: id, store: { nil }, engine: { nil })
        let other = KubeMCPServer(profileID: UUID(), store: { nil }, engine: { nil })
        let list = #"{"id":1,"method":"tools/list"}"#
        let catalog = await vm.handle(line: list, branch: nil) ?? ""
        #expect(catalog.contains("fleet_run"))
        #expect(!catalog.contains("fleet_unexpected"))
        #expect(!(await other.handle(line: list, branch: nil) ?? "").contains("fleet_run"))
        let run = #"{"id":2,"method":"tools/call","params":{"name":"fleet_run","arguments":{"selector":"os:linux","operation":"check","where":[{"local_user":"renaud"}]}}}"#
        #expect(await other.handle(line: run, branch: nil)?.contains("disconnected") == true)
        let result = await vm.handle(line: run, branch: nil) ?? ""
        #expect(result.contains("100000"))
        #expect(!result.contains("duplicate"))
        #expect(!result.contains("fixture-access"))
        #expect(SysopsFixture.lock.withLock { SysopsFixture.posts } == ["token", "token", "fleet_access", "fleet_run"])
        await #expect(throws: SysopsLink.Failure.self) { try await link.call("fleet_hosts", ["cursor": "large"]) }
        await #expect(throws: SysopsLink.Failure.self) { try await link.call("fleet_run", ["group": "other"]) }
        link.disconnect()
        await #expect(throws: SysopsLink.Failure.self) { try await link.call("fleet_access", [:]) }
    }
}

extension SysopsTests {
    @Test func codingAgentSettingsStayOnTheEnteredConsole() {
        for suffix in ["", "/", "/mcp", "/mcp/"] {
            let url = SysopsLink.settingsURL(for: " https://lab.invalid:28460" + suffix + " ")
            #expect(url?.absoluteString == "https://lab.invalid:28460/settings/advanced/coding-agents")
        }
        for invalid in ["http://lab.invalid", "https://user@lab.invalid", "https://lab.invalid/mcp?redirect=other"] {
            #expect(SysopsLink.settingsURL(for: invalid) == nil)
        }
    }

    @Test func accessGuidanceUsesTheResponseShape() throws {
        func access(_ text: String) -> [String: Any] {
            ["content": [["type": "text", "text": text]], "isError": false]
        }
        #expect(throws: SysopsLink.AccessIssue.closed) {
            try SysopsLink.accessGroups(access(#"{"enabled":false,"groups":[],"reason":"expired"}"#))
        }
        #expect(throws: SysopsLink.AccessIssue.noGroups) {
            try SysopsLink.accessGroups(access(#"{"enabled":true,"groups":[]}"#))
        }
        for text in ["bad response", #"{"enabled":true}"#, #"{"enabled":true,"groups":[{"name":" ","hosts":1,"operations":[]}]}"#] {
            #expect(throws: SysopsLink.AccessIssue.unreadable) { try SysopsLink.accessGroups(access(text)) }
        }
        var failed = access(#"{"enabled":true,"groups":[]}"#)
        failed["isError"] = true
        #expect(throws: SysopsLink.AccessIssue.unreadable) { try SysopsLink.accessGroups(failed) }
        let viewer = try SysopsLink.accessGroups(access(#"{"enabled":true,"groups":[{"name":"lab","hosts":5,"operations":[]}]}"#))
        #expect(viewer.first?.name == "lab")
    }

    /// A callback for another request is refused and the wait goes on (any
    /// local program could end a sign-in otherwise); this request's own
    /// denial ends it.
    @Test func consentDenialOnlyShowsGuidanceForTheCurrentRequest() async throws {
        final class Replies: @unchecked Sendable {
            private let lock = NSLock()
            private var codes: [Int] = []
            func add(_ c: Int) { lock.lock(); codes.append(c); lock.unlock() }
            var all: [Int] { lock.lock(); defer { lock.unlock() }; return codes }
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SysopsFixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let endpoint = try SysopsLink.endpoint(for: "https://lab.invalid")
        let stray = Replies()
        let broker = MCPOAuthBroker(session: session, fleetResource: endpoint) { url in
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
            func value(_ key: String) -> String { items.first { $0.name == key }?.value ?? "" }
            func callback(_ state: String) -> URL {
                URL(string: value("redirect_uri") + "?error=access_denied&state=" + state)!
            }
            let mine = callback(value("state"))
            URLSession.shared.dataTask(with: callback("wrong")) { _, response, _ in
                stray.add((response as? HTTPURLResponse)?.statusCode ?? 0)
                URLSession.shared.dataTask(with: mine).resume()
            }.resume()
            return true
        }
        do {
            _ = try await broker.authorizeServer(url: endpoint.absoluteString)
            Issue.record("Denied login succeeded")
        } catch MCPOAuthBroker.BrokerError.accessDenied {}
        #expect(stray.all == [400])
    }
}

extension SysopsTests {
    @Test func rememberedWorkspace() async throws {
        var records: [UUID: Data] = [:]
        let vault = SysopsVault(read: { records[$0] }, write: { records[$0] = $1 })
        let id = UUID()
        let state = MCPOAuthState(clientID: "fixture", authorizationEndpoint: "",
                                  tokenEndpoint: "https://lab.invalid/oauth/token", accessToken: "expired",
                                  refreshToken: "fixture-refresh", expiresAt: .distantPast)
        let grant = SysopsGrant(workspace: id, endpoint: try SysopsLink.endpoint(for: "https://lab.invalid"),
                                fingerprint: "test-pin", state: state)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SysopsFixture.self]
        let session = URLSession(configuration: config)
        try SysopsLogins(vault: vault).remember(SysopsLink(saved: grant, session: session), for: id)
        let relaunched = SysopsLogins(vault: vault)
        defer { SysopsLink.connections[id] = nil }
        let vm = KubeMCPServer(profileID: id, store: { nil }, engine: { nil },
                               restoreSysops: { await relaunched.restore(id, session: session) })
        let list = #"{"id":1,"method":"tools/list"}"#
        let result = await vm.handle(line: list, branch: nil) ?? ""
        #expect(result.contains("fleet_access") && !result.contains("fixture-access"))
        #expect(SysopsLink.connections[id]?.groups.first?.name == "lab")
        let updated = try JSONDecoder().decode(SysopsGrant.self, from: try #require(records[id]))
        #expect(updated.fingerprint == "test-pin" && updated.state.refreshToken == "rotated")
        #expect(throws: SysopsLink.Failure.self) { try updated.checked(for: UUID()) }
        try relaunched.forget(id)
        #expect(records.isEmpty && SysopsLink.connections[id] == nil)
        SysopsFixture.lock.withLock { SysopsFixture.posts = [] }
    }
}

extension SysopsTests {
    @Test("Owner socket installs a local browser grant on the selected remote workspace only")
    func remoteWorkspaceHandoff() async throws {
        let target = Profile(name: "remote", tool: .claude, authMode: .subscription, apiKey: nil)
        let other = Profile(name: "other", tool: .claude, authMode: .subscription, apiKey: nil)
        let id = target.id
        let path = NSTemporaryDirectory() + "sc-\(UUID().uuidString.prefix(6)).sock"
        let server = ACAutomationServer(unixSocketPath: path)
        var vault: [UUID: Data] = [:]
        let logins = SysopsLogins(vault: .init(read: { vault[$0] }, write: { vault[$0] = $1 }))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SysopsFixture.self]
        let session = URLSession(configuration: config)
        var bound: UUID?
        server.onSysops = { body in
            await SysopsWorkspace.handle(body, profile: { key in [target, other].first { $0.id == key } },
                                         bind: { bound = $0 }, logins: logins, session: session)
        }
        server.start()
        defer {
            server.stop()
            unlink(path)
            SysopsLink.connections[id] = nil
            SysopsFixture.lock.withLock { SysopsFixture.posts = [] }
        }
        try await Task.sleep(for: .milliseconds(100))
        func send(_ action: String, _ workspace: UUID, _ grant: String? = nil) async throws -> ControlClient.Response {
            try await Task.detached {
                var body: [String: Any] = ["workspace": workspace.uuidString, "action": action, "remember": true]
                body["grant"] = grant
                return try ControlClient(socketPath: path).request("POST", "/sysops/workspace", body: body)
            }.value
        }
        let state = MCPOAuthState(clientID: "fixture", authorizationEndpoint: "",
                                  tokenEndpoint: "https://lab.invalid/oauth/token", accessToken: "fixture-access",
                                  refreshToken: "fixture-refresh")
        let grant = SysopsGrant(workspace: id, endpoint: try SysopsLink.endpoint(for: "https://lab.invalid"),
                                fingerprint: "private-pin", state: state)
        let wire = try JSONEncoder().encode(grant).base64EncodedString()
        #expect(try await send("connect", other.id, wire).status == 400)
        #expect(try await send("status", UUID()).status == 404)
        #expect(bound == nil && vault.isEmpty)
        let response = try await send("connect", id, wire)
        #expect(response.status == 200 && bound == id && vault[id] != nil)
        #expect(try await send("connect", id, wire).status == 409)
        #expect(try await send("status", other.id).json["connected"] as? Bool == false)
        let status = try await send("status", id)
        let shown = try #require((status.json["status"] as? [String: Any]).flatMap(SysopsStatus.init(wire:)))
        #expect(shown.groups == ["lab"] && shown.remembered && shown.pinned)
        let encoded = String(decoding: try JSONSerialization.data(withJSONObject: status.json), as: UTF8.self)
        for secret in ["fixture-access", "fixture-refresh", "private-pin", wire] { #expect(!encoded.contains(secret)) }
        let vm = KubeMCPServer(profileID: id, store: { nil }, engine: { nil })
        let tools = await vm.handle(line: #"{"id":1,"method":"tools/list"}"#, branch: nil)
        #expect(tools?.contains("fleet_access") == true)
        #expect(try await send("forget", id).status == 200)
        #expect(vault.isEmpty && SysopsLink.connections[id] == nil)
    }

    @Test("a login store that refuses says why, saves nothing and leaves nothing connected")
    func refusedLoginStore() async throws {
        let target = Profile(name: "remote", tool: .claude, authMode: .subscription, apiKey: nil), id = target.id
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SysopsFixture.self]
        let session = URLSession(configuration: config)
        defer {
            SysopsLink.connections[id] = nil
            SysopsFixture.lock.withLock { SysopsFixture.posts = [] }
        }
        let logins = SysopsLogins(vault: .init(read: { _ in try SysopsVault.check(errSecInteractionNotAllowed); return nil },
                                               write: { _, _ in try SysopsVault.check(errSecInteractionNotAllowed) }))
        let state = MCPOAuthState(clientID: "fixture", authorizationEndpoint: "", tokenEndpoint: "https://lab.invalid/oauth/token",
                                  accessToken: "fixture-access", refreshToken: "fixture-refresh")
        let grant = SysopsGrant(workspace: id, endpoint: try SysopsLink.endpoint(for: "https://lab.invalid"), fingerprint: "p", state: state)
        let body: [String: Any] = ["workspace": id.uuidString, "action": "connect", "remember": true,
                                   "grant": try JSONEncoder().encode(grant).base64EncodedString()]
        let r = await SysopsWorkspace.handle(body, profile: { _ in target }, bind: { _ in }, logins: logins, session: session)
        let said = r.1["error"] as? String ?? ""
        #expect(r.0 == 500 && said.contains("Keychain is locked") && said.contains("-25308"), "\(r)")
        #expect(SysopsLink.connections[id] == nil)
        let status = await SysopsWorkspace.handle(["workspace": id.uuidString, "action": "status"], profile: { _ in target },
                                                  bind: { _ in }, logins: logins, session: session)
        #expect((status.1["problem"] as? String ?? "").contains("Keychain is locked"), "\(status)")
    }

    @Test("the login is readable with the screen locked, as a server's is")
    func savedForALockedScreen() {
        #expect(SysopsVault.access as String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        #expect(BACEnrollmentStore.keychainAccess as String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
    }
}
