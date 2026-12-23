import Foundation

/// `bromure-sidecar __mcp-hermes <delegation|display|browser>`: one of our
/// MCP servers for Hermes, whose gateway starts it once for every chat. Our
/// servers know their session from their tab, so this runs one of them per
/// tab and hands each call to the right one, by the tab our hook wrote into
/// it (`tagged`). A call with none goes to one that belongs to no tab.
extension HermesMCP {
    /// Our `initialize` to a server started later: its answer is ours alone.
    static let helloID = "bromure-hello"

    private final class Server {
        let process = Process(), input = Pipe(), output = Pipe()
    }

    static func run(_ name: String) -> Int32 {
        guard HermesSetup.servers.contains(name) else { return 2 }
        signal(SIGPIPE, SIG_IGN)
        let lock = NSLock()
        var servers: [String: Server] = [:]
        var hello: [String: Any]?

        func send(_ line: Data, to s: Server) {
            try? s.input.fileHandleForWriting.write(contentsOf: line.last == 0x0A ? line : line + Data([0x0A]))
        }
        func start(_ tab: String) -> Server? {
            let s = Server()
            s.process.executableURL = URL(fileURLWithPath: AgentHostPaths.executable)
            s.process.arguments = ["__mcp-" + name]
            var env = ProcessInfo.processInfo.environment
            // The gateway's own is the tab that happened to start it.
            env["TMUX_PANE"] = tab.split(separator: " ").first.map(String.init)
            s.process.environment = env
            s.process.standardInput = s.input
            s.process.standardOutput = s.output
            guard (try? s.process.run()) != nil else { return nil }
            Thread.detachNewThread {
                var rest = Data()
                while true {
                    let d = s.output.fileHandleForReading.availableData
                    if d.isEmpty { break }
                    rest += d
                    while let nl = rest.firstIndex(of: 0x0A) {
                        let line = Data(rest[rest.startIndex...nl])
                        rest = Data(rest[(nl + 1)...])
                        if !tab.isEmpty, let m = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                           m["id"] as? String == helloID { continue }
                        lock.lock()
                        do { try FileHandle.standardOutput.write(contentsOf: line) } catch { exit(0) }
                        lock.unlock()
                    }
                }
            }
            if !tab.isEmpty, let hello {
                var h = hello
                h["id"] = helloID
                for m in [h, ["jsonrpc": "2.0", "method": "notifications/initialized"]] {
                    if let d = try? JSONSerialization.data(withJSONObject: m) { send(d, to: s) }
                }
            }
            return s
        }
        func stop(_ s: Server) { try? s.input.fileHandleForWriting.close() }

        guard let base = start("") else { return 1 }
        while let text = readLine(strippingNewline: false) {
            let (tab, line) = untagged(Data(text.utf8))
            if tab.isEmpty {
                send(line, to: base)
                if let m = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] {
                    if m["method"] as? String == "initialize" { hello = m }
                    // A cancelled call may be any tab's.
                    if m["method"] as? String == "notifications/cancelled" { servers.values.forEach { send(line, to: $0) } }
                }
                continue
            }
            if servers[tab]?.process.isRunning != true {
                // The tabs that closed since.
                let live = Set(Tmux.run(["list-panes", "-a", "-F", "#{pane_id} #{pid}"], timeout: 5).out.split(separator: "\n").map(String.init))
                for (t, s) in servers where !live.contains(t) { stop(s); servers[t] = nil }
                servers[tab] = start(tab)
            }
            if let s = servers[tab] {
                send(line, to: s)
            } else if let id = ((try? JSONSerialization.jsonObject(with: line)) as? [String: Any])?["id"],
                      let d = try? JSONSerialization.data(withJSONObject: [
                        "jsonrpc": "2.0", "id": id,
                        "error": ["code": -32000, "message": "Bromure Sidecar couldn't start this tool. Try again."]] as [String: Any]) {
                lock.lock()
                try? FileHandle.standardOutput.write(contentsOf: d + Data([0x0A]))
                lock.unlock()
            }
        }
        ([base] + servers.values).forEach(stop)
        return 0
    }
}
