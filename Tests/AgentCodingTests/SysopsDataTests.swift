import CryptoKit
import Foundation
import Testing
@testable import bromure_ac

private final class DataConsole: URLProtocol, @unchecked Sendable {
    static let id = "exp-abcdefghijklmnop"
    static let bigID = "exp-abcdefghijklmnox"
    static let big = Data(repeating: 42, count: SysopsExport.chunkSize + 7)
    static let origin = "https://data.invalid:28460"
    static let path = "/v1/agent-access/exports/" + id
    static let payload = Data(base64Encoded: "H4sIAAAAAAAC/6uu5QIABrCh3QMAAAA=")!
    static let methods = ["data_sources", "data_search", "data_get", "data_stats", "data_export", "data_export_status"]
    static func status(_ bytes: Data, url: String = origin + path) -> [String: Any] {
        ["export_id": id, "status": "done", "rows": 1, "bytes": bytes.count, "truncated": true,
         "sha256": SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
         "download": ["url": url, "auth": "bearer", "method": "GET"]]
    }
    static func content(_ data: [String: Any]) -> [String: Any] {
        let bytes = try! JSONSerialization.data(withJSONObject: data)
        return ["content": [["type": "text", "text": String(decoding: bytes, as: UTF8.self)]], "isError": false]
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        func send(_ bytes: Data, _ status: Int = 200, _ headers: [String: String] = [:]) {
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !bytes.isEmpty { client?.urlProtocol(self, didLoad: bytes) }
            client?.urlProtocolDidFinishLoading(self)
        }
        let signedInBeforeGrant = request.value(forHTTPHeaderField: "Authorization") == "Bearer before-grant"
        guard signedInBeforeGrant || request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic",
              let url = request.url, url.host == "data.invalid", url.port == 28460 else { send(Data(), 401); return }
        if url.lastPathComponent == Self.bigID {
            let end = SysopsExport.chunkSize
            for range in [0..<end, end..<Self.big.count] {
                let span = "\(range.lowerBound)-\(range.upperBound - 1)"
                if request.value(forHTTPHeaderField: "Range") == "bytes=" + span {
                    send(Self.big.subdata(in: range), 206, ["Content-Range": "bytes " + span + "/\(Self.big.count)"])
                    return
                }
            }
            send(Data(), 416)
            return
        }
        if url.path == Self.path {
            let span = "0-\(Self.payload.count - 1)"
            guard request.value(forHTTPHeaderField: "Range") == "bytes=" + span else { send(Data(), 416); return }
            send(Self.payload, 206, ["Content-Range": "bytes " + span + "/\(Self.payload.count)"])
            return
        }
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = stream.read(&chunk, maxLength: chunk.count)
                if count <= 0 { break }
                data.append(contentsOf: chunk.prefix(count))
            }
        }
        guard let rpc = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let method = rpc["method"] as? String else { send(Data(), 400); return }
        let result: [String: Any]
        switch method {
        case "initialize": result = ["protocolVersion": "2025-06-18"]
        case "notifications/initialized": send(Data(), 202); return
        case "tools/list":
            let tools = ["fleet_access", "fleet_hosts", "fleet_run", "fleet_job", "fleet_job_hosts", "fleet_job_cancel", "fleet_jobs",
                         "data_delete", "data_export_download", "data_sources"] + Self.methods
            result = ["tools": tools.map { ["name": $0] }]
        case "tools/call":
            let params = rpc["params"] as! [String: Any]
            let args = params["arguments"] as! [String: Any]
            switch params["name"] as? String {
            case "fleet_access":
                result = signedInBeforeGrant
                    ? Self.content(["enabled": true, "groups": [["name": "lab", "hosts": 3, "operations": ["check"]]]])
                    : Self.content(["enabled": false, "groups": []])
            case "data_sources":
                result = Self.content(["sources": [["family": "logs", "open": !signedInBeforeGrant], ["family": "security", "open": false]]])
            case "data_search": result = Self.content(["query": args, "next_cursor": "second", "more": true])
            case "data_get", "data_stats", "data_export": result = Self.content(["export_id": Self.id])
            case "data_export_status":
                if args["export_id"] as? String == "exp-aaaaaaaaaaaaaaaa" {
                    result = ["isError": true, "content": [["type": "text", "text": "not_open"]]]
                } else if args["export_id"] as? String == Self.bigID {
                    var status = Self.status(Self.big, url: Self.origin + "/v1/agent-access/exports/" + Self.bigID)
                    status["export_id"] = Self.bigID
                    result = Self.content(status)
                } else { result = Self.content(Self.status(Self.payload)) }
            default: send(Data(), 403); return
            }
        default: send(Data(), 400); return
        }
        send(try! JSONSerialization.data(withJSONObject: ["id": rpc["id"]!, "result": result]))
    }
}

@MainActor
struct SysopsDataTests {
    @Test func exportToolsStayTogetherWhenGrantsChange() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DataConsole.self]
        let link = SysopsLink(endpoint: try SysopsLink.endpoint(for: DataConsole.origin),
                              state: MCPOAuthState(clientID: "test", authorizationEndpoint: "", tokenEndpoint: "", accessToken: "before-grant"),
                              session: URLSession(configuration: config))
        let id = UUID()
        var writes = 0
        link.guestFiles = { op in if op["op"] as? String == "write" { writes += 1 } }
        try await link.loadTools()
        #expect(link.dataFamilies.isEmpty)
        SysopsLink.connections[id] = link
        defer { SysopsLink.connections[id] = nil; link.disconnect() }
        let server = KubeMCPServer(profileID: id, store: { nil }, engine: { nil })
        // Claude caches this single tools/list, even when a grant opens later.
        let list = await server.handle(line: #"{"id":1,"method":"tools/list"}"#, branch: nil) ?? ""
        let rpc = try #require(JSONSerialization.jsonObject(with: Data(list.utf8)) as? [String: Any])
        let result = try #require(rpc["result"] as? [String: Any])
        let tools = try #require(result["tools"] as? [[String: Any]])
        let names = tools.compactMap { $0["name"] as? String }.filter { $0.hasPrefix("data_export") }
        #expect(names.sorted() == ["data_export", "data_export_download", "data_export_status"])
        func download(_ exportID: String) async -> String {
            let line = #"{"id":2,"method":"tools/call","params":{"name":"data_export_download","arguments":{"export_id":"\#(exportID)"}}}"#
            return await server.handle(line: line, branch: nil) ?? ""
        }
        #expect(await download("exp-aaaaaaaaaaaaaaaa").contains("not_open"))
        #expect(writes == 0)
        // Same connection and same cached list, now an authorized export.
        #expect(await download(DataConsole.id).contains("Downloads"))
        #expect(writes > 0)
    }

    @Test func dataOnlyVM() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DataConsole.self]
        let link = SysopsLink(endpoint: try SysopsLink.endpoint(for: DataConsole.origin),
                              state: MCPOAuthState(clientID: "test", authorizationEndpoint: "", tokenEndpoint: "", accessToken: "synthetic"),
                              session: URLSession(configuration: config))
        try await link.loadTools()
        #expect(link.groups.isEmpty)
        #expect(link.dataFamilies == ["logs"])
        let names = link.tools.compactMap { $0["name"] as? String }
        #expect(names.sorted() == (DataConsole.methods + ["fleet_access", "data_export_download"]).sorted())
        let id = UUID()
        SysopsLink.connections[id] = link
        defer { SysopsLink.connections[id] = nil }
        let vm = KubeMCPServer(profileID: id, store: { nil }, engine: { nil })
        let other = KubeMCPServer(profileID: UUID(), store: { nil }, engine: { nil })
        let query = #"{"id":7,"method":"tools/call","params":{"name":"data_search","arguments":{"source":"logs.events","cursor":"first","filters":{"host":"example"}}}}"#
        let page = await vm.handle(line: query, branch: nil) ?? ""
        #expect(page.contains("example") && page.contains("first") && page.contains("second"))
        #expect(!page.contains("synthetic"))
        #expect(await other.handle(line: query, branch: nil)?.contains("disconnected") == true)
        for name in ["data_delete", "fleet_run"] {
            await #expect(throws: SysopsLink.Failure.self) { try await link.call(name, [:]) }
        }
        var ops: [String] = []
        var output = Data()
        link.guestFiles = { op in
            ops.append(op["op"] as! String)
            if op["op"] as? String == "write" {
                #expect(op["staged"] as? Bool == true)
                output.append(Data(base64Encoded: op["data"] as! String)!)
            }
        }
        let download = #"{"id":8,"method":"tools/call","params":{"name":"data_export_download","arguments":{"export_id":"exp-abcdefghijklmnop"}}}"#
        let receipt = await vm.handle(line: download, branch: nil) ?? ""
        #expect(receipt.contains("Downloads") && receipt.contains("truncated") && !receipt.contains("synthetic"))
        #expect(ops == ["mkdir", "write", "write", "rename"])
        #expect(output == DataConsole.payload)
        await #expect(throws: SysopsLink.Failure.self) {
            try await link.call("data_export_download", ["export_id": DataConsole.id, "path": "custom"])
        }
        ops.removeAll()
        output.removeAll()
        func poll() async throws -> String {
            let result = try await link.call("data_export_download", ["export_id": DataConsole.bigID])
            return (result["content"] as? [[String: String]])?.first?["text"] ?? ""
        }
        var current = try await poll()
        #expect(current.contains("downloading") && current.contains("received_bytes"))
        for _ in 0..<600 where current.contains("downloading") {
            try await Task.sleep(for: .milliseconds(20))
            current = try await poll()
        }
        #expect(current.contains("Downloads"))
        #expect(try await poll() == current)
        #expect(ops == ["mkdir", "write", "write", "write", "rename"])
        #expect(output == DataConsole.big)
        link.disconnect()
        await #expect(throws: SysopsLink.Failure.self) { try await link.call("data_sources", [:]) }
    }

    @Test func boundedTransferAndDiscard() async throws {
        let endpoint = try SysopsLink.endpoint(for: DataConsole.origin)
        let bytes = Data(repeating: 9, count: SysopsExport.chunkSize + 7)
        let export = try SysopsExport(status: DataConsole.content(DataConsole.status(bytes)), id: DataConsole.id, endpoint: endpoint)
        for mode in ["ok", "corrupt", "disconnect", "short"] {
            var active = true
            var ops: [String] = []
            var lengths: [Int] = []
            do {
                _ = try await export.save(files: { op in ops.append(op["op"] as! String) }, active: { active }) { range in
                    lengths.append(range.count)
                    var chunk = bytes.subdata(in: range)
                    if range.lowerBound > 0 {
                        if mode == "corrupt" { chunk[0] = 1 }
                        if mode == "short" { chunk.removeLast() }
                        if mode == "disconnect" { active = false }
                    }
                    return chunk
                }
                #expect(mode == "ok")
                #expect(ops == ["mkdir", "write", "write", "write", "rename"])
            } catch {
                #expect(mode != "ok")
                #expect(ops.last == "remove" && !ops.contains("rename"))
            }
            #expect(lengths == [SysopsExport.chunkSize, 7])
        }
    }

    @Test func downloadIsBoundToTheConsoleAndID() throws {
        let endpoint = try SysopsLink.endpoint(for: DataConsole.origin)
        for invalid in ["https://other.invalid" + DataConsole.path, DataConsole.origin + "/other",
                        DataConsole.origin + DataConsole.path + "?key=x", "http://data.invalid:28460" + DataConsole.path] {
            let status = DataConsole.content(DataConsole.status(DataConsole.payload, url: invalid))
            #expect(throws: SysopsLink.Failure.self) {
                try SysopsExport(status: status, id: DataConsole.id, endpoint: endpoint)
            }
        }
        #expect(!SysopsExport.validID("../bad"))
    }
}
