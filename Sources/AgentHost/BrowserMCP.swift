import Darwin
import Foundation

/// `bromure-sidecar __mcp-browser`: the browser's stdio MCP server an agent
/// runs. The tool list is answered here; each call goes to the Sidecar.
enum BrowserMCP {
    static func run() -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        while let line = readLine() {
            guard let msg = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let reply = answer(msg, call: callSidecar),
                  let out = try? JSONSerialization.data(withJSONObject: reply, options: [.withoutEscapingSlashes])
            else { continue }
            do { try FileHandle.standardOutput.write(contentsOf: out + Data([0x0A])) } catch { return 0 }
        }
        return 0
    }

    /// The reply to one JSON-RPC message; nil for a notification.
    static func answer(_ msg: [String: Any], call: ([String: Any]) -> [String: Any]) -> [String: Any]? {
        guard let id = msg["id"] else { return nil }
        func result(_ r: [String: Any]) -> [String: Any] { ["jsonrpc": "2.0", "id": id, "result": r] }
        switch msg["method"] as? String ?? "" {
        case "initialize":
            return result(["protocolVersion": "2025-03-26",
                           "serverInfo": ["name": "bromure-browser", "version": "1.0.0"],
                           "capabilities": ["tools": ["listChanged": false]],
                           "instructions": BrowserMCPCatalog.instructions(.machine)])
        case "ping": return result([:])
        case "tools/list": return result(["tools": BrowserMCPCatalog.tools(.machine)])
        case "tools/call": return call(msg)
        default:
            return ["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found"]]
        }
    }

    private static func callSidecar(_ msg: [String: Any]) -> [String: Any] {
        let body = (try? JSONSerialization.data(withJSONObject: msg)) ?? Data()
        let limit = BrowserCallHub.windowWait + BrowserCallHub.ackWait + BrowserCallHub.replyWait + 10
        if let fd = MachineLinker.connectUnix(AgentHostPaths.controlSocket.path) {
            defer { close(fd) }
            var tv = timeval(tv_sec: Int(limit), tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            ControlServer.writeAll(fd, Data("POST /browser/call HTTP/1.1\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8) + body)
            var data = Data(), buf = [UInt8](repeating: 0, count: 65536)
            while true {
                let n = read(fd, &buf, buf.count)
                if n <= 0 { break }
                data.append(contentsOf: buf[0..<n])
            }
            if let sep = data.range(of: Data("\r\n\r\n".utf8)),
               let reply = (try? JSONSerialization.jsonObject(with: data[sep.upperBound...])) as? [String: Any],
               reply["jsonrpc"] != nil {
                return reply
            }
        }
        return ["jsonrpc": "2.0", "id": msg["id"] ?? NSNull(), "result": [
            "content": [["type": "text", "text": "Bromure Sidecar isn't answering on this computer, and the browser goes through it. Tell your user to check that it's running."]],
            "isError": true]]
    }
}

/// `POST /vms/<id>/tunnel {port}`: a stream to a port on this machine's
/// loopback, for the browser in a Bromure window. The caller can already run
/// commands here, so this opens nothing new to it; the window's side decides
/// which ports a page may reach (MachineLoopbackProxy).
enum LoopbackTunnel {
    static func serve(_ client: Int32, port: Int) {
        guard (1...65535).contains(port), let sock = connect(port) else {
            let msg = #"{"error":"Nothing is listening on that port"}"#
            ControlServer.writeAll(client, Data(("HTTP/1.1 502 Bad Gateway\r\nContent-Type: application/json\r\n"
                + "Content-Length: \(msg.utf8.count)\r\nConnection: close\r\n\r\n" + msg).utf8))
            close(client)
            return
        }
        ControlServer.writeAll(client, Data(
            "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nConnection: close\r\n\r\n".utf8))
        FatForward.splice(client, sock)   // closes both
    }

    /// IPv4 first, then IPv6: a dev server on `localhost` may have only one.
    static func connect(_ port: Int) -> Int32? {
        let p = in_port_t(UInt16(port).bigEndian)
        var v4 = sockaddr_in()
        v4.sin_family = sa_family_t(AF_INET); v4.sin_port = p
        v4.sin_addr.s_addr = inet_addr("127.0.0.1")
        var v6 = sockaddr_in6()
        v6.sin6_family = sa_family_t(AF_INET6); v6.sin6_port = p
        v6.sin6_addr = in6addr_loopback
        return dial(AF_INET, &v4) ?? dial(AF_INET6, &v6)
    }

    private static func dial<A>(_ family: Int32, _ addr: inout A) -> Int32? {
        let fd = socket(family, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<A>.size))
            }
        }
        if ok == 0 { return fd }
        close(fd)
        return nil
    }
}
