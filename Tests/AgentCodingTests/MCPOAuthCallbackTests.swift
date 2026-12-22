import Foundation
import Testing
@testable import bromure_ac

@Suite("MCP OAuth callback")
struct MCPOAuthCallbackTests {
    private func listener() throws -> (fd: Int32, port: UInt16) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = UInt32(INADDR_LOOPBACK).bigEndian
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, len) == 0 && listen(fd, 4) == 0 && getsockname(fd, $0, &len) == 0
            }
        }
        try #require(ok)
        return (fd, UInt16(bigEndian: addr.sin_port))
    }

    @Test("A stray request doesn't end the wait for the browser's callback")
    func strayRequests() async throws {
        let (fd, port) = try listener()
        defer { close(fd) }
        async let result = Task.detached { MCPOAuthBroker.awaitCallback(on: fd, state: "right", timeout: 20) }.value
        func get(_ path: String) async throws -> Int {
            let (_, r) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)\(path)")!)
            return (r as? HTTPURLResponse)?.statusCode ?? 0
        }
        #expect(try await get("/favicon.ico") == 400)
        #expect(try await get("/callback?code=evil&state=wrong") == 400)
        #expect(try await get("/callback?code=good&state=right") == 200)
        #expect(try await result.get() == "good")
    }

    @Test("Nobody calling back ends in a timeout, or at once when cancelled")
    func timeout() throws {
        let (fd, _) = try listener()
        defer { close(fd) }
        let start = Date()
        #expect(throws: (any Error).self) { try MCPOAuthBroker.awaitCallback(on: fd, state: "s", timeout: 0.5).get() }
        #expect(throws: (any Error).self) {
            try MCPOAuthBroker.awaitCallback(on: fd, state: "s", timeout: 600) { true }.get()
        }
        #expect(Date().timeIntervalSince(start) < 5)
    }
}
