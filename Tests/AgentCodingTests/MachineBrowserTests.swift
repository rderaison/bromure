import Foundation
import Testing
@testable import bromure_ac

/// A Sidecar's agents' browser calls: the hub on the machine, the relay in
/// the app, and `localhost` carried to the browser.
@Suite("A machine's browser", .serialized)
struct MachineBrowserTests {
    private static func pair() -> (Int32, Int32) {
        var sp: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &sp) == 0)
        return (sp[0], sp[1])
    }

    /// The machine's control API, as far as `browser-calls`: reads the
    /// request, says 200 and parks the connection.
    private static func dialer(_ hub: BrowserCallHub, status: String = "200 OK") -> MachineStream.Dial {
        {
            let (mine, theirs) = pair()
            Thread.detachNewThread {
                var data = Data(), buf = [UInt8](repeating: 0, count: 4096)
                while data.range(of: Data("}".utf8)) == nil {
                    let n = read(theirs, &buf, buf.count)
                    guard n > 0 else { close(theirs); return }
                    data.append(contentsOf: buf[0..<n])
                }
                let head = data.range(of: Data("\r\n\r\n".utf8))!
                let body = (try? JSONSerialization.jsonObject(with: data[head.upperBound...])) as? [String: Any] ?? [:]
                _ = MachineLinkHub.writeAll(theirs, Data("HTTP/1.1 \(status)\r\nConnection: close\r\n\r\n".utf8))
                guard status.hasPrefix("200") else { close(theirs); return }
                hub.park(fd: theirs, client: body["client"] as? String ?? "?", idle: 0)
            }
            return mine
        }
    }

    private static func ask(_ hub: BrowserCallHub, _ msg: [String: Any]) async -> [String: Any] {
        let box = UncheckedSendableBox(msg)
        return await withCheckedContinuation { (c: CheckedContinuation<UncheckedSendableBox<[String: Any]>, Never>) in
            Thread.detachNewThread { c.resume(returning: UncheckedSendableBox(hub.answer(box.value))) }
        }.value
    }

    private static func text(_ reply: [String: Any]) -> String? {
        ((reply["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String
    }

    @Test("Calls in a row are each answered by the app, under the agent's own id", .timeLimit(.minutes(1)))
    func callsInARow() async {
        let hub = BrowserCallHub()
        let big = String(repeating: "x", count: 3 << 20)   // a screenshot's size
        let relay = BrowserCallRelay(machine: UUID(), mirror: false, dial: Self.dialer(hub)) { line in
            let m = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
            let name = (m?["params"] as? [String: Any])?["name"] as? String ?? ""
            return BrowserCallRelay.refusal(line, name == "big" ? big : "did \(name)")
        }
        relay.start()
        defer { relay.stop() }
        for i in 0..<12 {
            let r = await Self.ask(hub, ["jsonrpc": "2.0", "id": "c\(i)", "method": "tools/call", "params": ["name": "t\(i)"]])
            #expect(r["id"] as? String == "c\(i)")
            #expect(Self.text(r) == "did t\(i)")
        }
        let r = await Self.ask(hub, ["id": 1, "method": "tools/call", "params": ["name": "big"]])
        #expect(Self.text(r) == big)
    }

    /// A window that answers every call with its own name, or drops it.
    private static func window(_ hub: BrowserCallHub, _ name: String, idle: TimeInterval, drops: Bool = false) -> Int32 {
        let (mine, theirs) = pair()
        hub.park(fd: theirs, client: name, idle: idle)
        Thread.detachNewThread {
            var pending = Data()
            guard BrowserCallHub.line(mine, &pending, within: 20) != nil else { close(mine); return }
            if !drops {
                _ = MachineLinkHub.writeAll(mine, Data("bromure-ack\n{\"id\":0,\"result\":{\"by\":\"\(name)\"}}\n".utf8))
            }
            close(mine)
        }
        return mine
    }

    @Test("A call goes to the window used last, and to another once that one is gone", .timeLimit(.minutes(1)))
    func lastUsedWindow() async throws {
        let hub = BrowserCallHub()
        func by(_ r: [String: Any]) -> String? { (r["result"] as? [String: Any])?["by"] as? String }
        _ = Self.window(hub, "laptop", idle: 5)
        _ = Self.window(hub, "office", idle: 600)
        #expect(by(await Self.ask(hub, ["id": 1])) == "laptop")
        // The laptop parks again in a moment: the office doesn't get the next.
        Thread.detachNewThread { Thread.sleep(forTimeInterval: 0.6); _ = Self.window(hub, "laptop", idle: 5) }
        #expect(by(await Self.ask(hub, ["id": 2])) == "laptop")
        // It never comes back: the office does, after the grace.
        #expect(by(await Self.ask(hub, ["id": 3])) == "office")
    }

    @Test("A dropped call isn't done again, and says so; no window says that", .timeLimit(.minutes(1)))
    func dropped() async {
        let hub = BrowserCallHub()
        _ = Self.window(hub, "a", idle: 1, drops: true)
        #expect(Self.text(await Self.ask(hub, ["id": 1])) == BrowserCallHub.lostText)
        #expect(hub.call(Data("{}".utf8), windowWait: 0.1) == .noWindow)
        // A window that hung up while parked isn't handed anything.
        let (mine, theirs) = Self.pair()
        hub.park(fd: theirs, client: "gone", idle: 0)
        #expect(hub.parkedCount == 1)
        close(mine)
        #expect(hub.parkedCount == 0)
        // One that takes the call and says nothing: a dead link.
        let (silent, end) = Self.pair()
        hub.park(fd: end, client: "silent", idle: 0)
        #expect(hub.call(Data("{}".utf8), windowWait: 1, ackWait: 0.2) == .lost)
        close(silent)
    }

    @Test("A machine that refuses the stream isn't asked in a loop", .timeLimit(.minutes(1)))
    func refused() async throws {
        let count = UncheckedSendableBox(NSMutableArray())
        let inner = Self.dialer(BrowserCallHub(), status: "404 Not Found")
        let lock = NSLock()
        let relay = BrowserCallRelay(machine: UUID(), mirror: false, dial: {
            lock.lock(); count.value.add(1); lock.unlock()
            return inner()
        }) { _ in nil }
        relay.start()
        try await Task.sleep(nanoseconds: 2_000_000_000)
        relay.stop()
        lock.lock(); defer { lock.unlock() }
        #expect((1...3).contains(count.value.count))   // 0, 0.5, 1.5 s
    }

    @Test("Only loopback addresses have a port to open")
    func loopbackPorts() {
        #expect(MachineLoopbackProxy.loopbackPort("http://localhost:3000/a?b") == 3000)
        #expect(MachineLoopbackProxy.loopbackPort("http://127.0.0.1:8000") == 8000)
        #expect(MachineLoopbackProxy.loopbackPort("http://[::1]:5173/") == 5173)
        #expect(MachineLoopbackProxy.loopbackPort("http://app.localhost:4000") == 4000)
        #expect(MachineLoopbackProxy.loopbackPort("http://localhost") == 80)
        #expect(MachineLoopbackProxy.loopbackPort("https://LOCALHOST/") == 443)
        for other in ["https://example.com:3000", "http://localhost.evil.com:3000", "http://127.evil.com:3000",
                      "http://192.168.1.4:3000", "http://notlocalhost:3000", "about:blank", "file:///etc/hosts", ""] {
            #expect(MachineLoopbackProxy.loopbackPort(other) == nil, "\(other)")
        }
    }

    @Test("The browser's proxy: loopback and an opened port only, and only for its own VM")
    func proxyRefuses() throws {
        let proxy = try #require(MachineLoopbackProxy(tunnel: { _ in nil }))
        #expect(!proxy.isOpen(3000))
        proxy.open(url: "http://localhost:3000/x")
        proxy.open([8000, 0, 70000, -1])
        #expect(proxy.isOpen(3000) && proxy.isOpen(8000) && !proxy.isOpen(0) && !proxy.isOpen(70000) && !proxy.isOpen(5432))
        proxy.open(url: "https://example.com:6000")
        #expect(!proxy.isOpen(6000))
        // A new VM starts with nothing opened.
        proxy.setPeer(mac: "52:54:00:00:00:01")
        #expect(!proxy.isOpen(3000))
        // This process isn't the browser's VM: hung up on before a word.
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET); a.sin_port = in_port_t(UInt16(proxy.port).bigEndian)
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, 16) } }
        #expect(rc == 0)
        var b: UInt8 = 0
        #expect(read(fd, &b, 1) <= 0)
    }

    /// One CONNECT through the SOCKS server; its reply code, and the stream.
    private func socks(_ address: [UInt8], _ port: Int, _ connect: @escaping @Sendable (String, Int) -> Int32?) -> (UInt8?, Int32) {
        let (mine, theirs) = Self.pair()
        Thread.detachNewThread { FatForward.handleSocks(theirs, connect: connect) }
        let ask: [UInt8] = [5, 1, 0] + [5, 1, 0] + address + [UInt8(port >> 8), UInt8(port & 255)]
        _ = MachineLinkHub.writeAll(mine, Data(ask))
        var got = [UInt8](), b: UInt8 = 0
        while got.count < 12, read(mine, &b, 1) == 1 { got.append(b) }
        return (got.count > 3 ? got[3] : nil, mine)
    }

    @Test("localhost reaches the machine by name, IPv4 or IPv6; what's refused says so", .timeLimit(.minutes(1)))
    func socksAddresses() {
        for (address, name) in [([3, 9] + Array("localhost".utf8), "localhost"), ([1, 127, 0, 0, 1], "127.0.0.1"),
                                ([4] + [UInt8](repeating: 0, count: 15) + [1], "::1")] {
            let (code, fd) = socks(address, 3000) { host, port in
                guard host == name, port == 3000 else { return nil }
                let (a, b) = Self.pair()
                _ = MachineLinkHub.writeAll(b, Data("hello".utf8))
                close(b)
                return a
            }
            #expect(code == 0, "\(name)")
            var buf = [UInt8](repeating: 0, count: 5)
            #expect(recv(fd, &buf, 5, MSG_WAITALL) == 5 && buf == Array("hello".utf8))
            close(fd)
        }
        let (code, fd) = socks([1, 10, 0, 0, 1], 22) { _, _ in nil }
        #expect(code == 5)
        close(fd)
    }

    @Test("A local address typed without a scheme opens over http")
    @MainActor func typedAddress() {
        #expect(BrowserPaneModel.normalize("localhost:3000") == "http://localhost:3000")
        #expect(BrowserPaneModel.normalize("127.0.0.1:8080/a") == "http://127.0.0.1:8080/a")
        #expect(BrowserPaneModel.normalize("localhost") == "http://localhost")
        #expect(BrowserPaneModel.normalize("example.com") == "https://example.com")
        #expect(BrowserPaneModel.normalize("https://localhost:3000") == "https://localhost:3000")
        #expect(BrowserPaneModel.normalize("localhosting deals").hasPrefix("https://www.google.com/search"))
    }

    @Test("The tools read the tab on screen, else the first page")
    func tabOnScreen() {
        let targets: [[String: Any]] = [["id": "w", "type": "service_worker"], ["id": "a", "type": "page"], ["id": "b", "type": "page"]]
        #expect(BrowserCDP.pick(targets, wanted: "b")?["id"] as? String == "b")
        #expect(BrowserCDP.pick(targets, wanted: "closed")?["id"] as? String == "a")
        #expect(BrowserCDP.pick(targets, wanted: nil)?["id"] as? String == "a")
        #expect(BrowserCDP.pick([], wanted: "a") == nil)
    }

    @Test("Chromium's reply is whole at its Content-Length, not when the connection ends")
    func wholeReply() {
        func whole(_ s: String) -> Bool { CDPWSConnection.isWholeResponse(Data(s.utf8)) }
        #expect(!whole("HTTP/1.1 200 OK\r\nContent-Length: 4\r\n"))
        #expect(!whole("HTTP/1.1 200 OK\r\nContent-Length:4\r\n\r\n[{}"))
        #expect(whole("HTTP/1.1 200 OK\r\ncontent-length: 4\r\nX: y\r\n\r\n[{}]"))
        #expect(!whole("HTTP/1.1 200 OK\r\n\r\n[{}]"))   // no length: to the end
    }

    @Test("A server passing these streams on doesn't take them for changes")
    func notAChange() {
        for verb in ["browser-calls", "tunnel"] {
            #expect(!ACAutomationServer.isMutating("POST", path: "/vms/\(UUID())/\(verb)"))
        }
        #expect(ACAutomationServer.isMutating("POST", path: "/vms/x/restart"))
    }
}
