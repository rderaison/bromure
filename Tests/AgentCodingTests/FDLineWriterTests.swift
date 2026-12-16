import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// The bridges' replies to a guest go out through FDLineWriter, off the main
/// thread: a guest that stops reading used to freeze the app in write(2)
/// (a sample showed the main thread parked in
/// TaskMCPVsockBridge.Connection.writeLine → write for good).
@Suite("FDLineWriter: writes that can't freeze the main thread", .serialized)
@MainActor
struct FDLineWriterTests {
    static func pair() -> (Int32, Int32) {
        var sv: [Int32] = [0, 0]
        #if os(Linux)
        _ = socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, &sv)
        #else
        _ = socketpair(AF_UNIX, SOCK_STREAM, 0, &sv)
        #endif
        return (sv[0], sv[1])
    }

    /// Everything `fd` delivers until EOF or `limit` bytes.
    nonisolated static func drain(_ fd: Int32, limit: Int) -> Data {
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while out.count < limit {
            let n = fdRead(fd, &buf, buf.count)
            if n <= 0 { break }
            out.append(contentsOf: buf[0..<n])
        }
        return out
    }

    /// Runs the main queue until `cond` holds or `timeout` passes.
    func wait(_ timeout: TimeInterval = 5, _ cond: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while !cond(), Date() < end { try? await Task.sleep(nanoseconds: 10_000_000) }
        return cond()
    }

    @Test("lines arrive whole and in order, and each reports written")
    func order() async throws {
        let (a, b) = Self.pair()
        defer { fdClose(a); fdClose(b) }
        let w = FDLineWriter(fd: a, label: "test") {}
        var done: [Bool] = []
        let lines = (0..<200).map { "line \($0) " + String(repeating: "x", count: $0 * 97) }
        let expected = lines.map { $0 + "\n" }.joined()
        let reader = Task.detached { Self.drain(b, limit: expected.utf8.count) }
        for l in lines { w.sendLine(l) { done.append($0) } }
        let got = await reader.value
        #expect(String(decoding: got, as: UTF8.self) == expected)
        #expect(await wait { done.count == lines.count })
        #expect(done.allSatisfy { $0 })
    }

    @Test("a peer that never reads: send returns at once, and the stall cuts the connection")
    func stall() async throws {
        let (a, b) = Self.pair()
        defer { fdClose(a); fdClose(b) }
        var failed = false
        var results: [Bool] = []
        let w = FDLineWriter(fd: a, label: "test", stallTimeout: 0.3) { failed = true }
        let big = String(repeating: "y", count: 4 << 20)   // far past any socket buffer
        let t0 = Date()
        w.sendLine(big) { results.append($0) }
        w.sendLine("after") { results.append($0) }
        #expect(Date().timeIntervalSince(t0) < 0.2, "send blocked the caller")
        #expect(await wait { failed && results.count == 2 })
        #expect(results == [false, false])
        // Failed: later sends report false without writing.
        var late: Bool?
        w.sendLine("later") { late = $0 }
        #expect(await wait { late != nil })
        #expect(late == false)
    }

    @Test("close wakes a blocked write and runs its close only after the writer let go of the fd")
    func closeWakes() async throws {
        let (a, b) = Self.pair()
        defer { fdClose(b) }
        var result: Bool?
        var closedAt: Date?
        let w = FDLineWriter(fd: a, label: "test", stallTimeout: 60) {}
        w.sendLine(String(repeating: "z", count: 4 << 20)) { result = $0 }
        try await Task.sleep(nanoseconds: 100_000_000)   // the write is blocked now
        let t0 = Date()
        w.close { closedAt = Date(); fdClose(a) }
        #expect(await wait(3) { closedAt != nil && result != nil })
        #expect(result == false)
        #expect(closedAt.map { $0.timeIntervalSince(t0) < 2 } == true, "close waited for the stall timeout")
    }

    @Test("too much queued fails the connection instead of growing without bound")
    func overflow() async throws {
        let (a, b) = Self.pair()
        defer { fdClose(a); fdClose(b) }
        var failed = false
        var result: Bool?
        let w = FDLineWriter(fd: a, label: "test", stallTimeout: 60, maxQueued: 1 << 20) { failed = true }
        w.send(Data(count: 2 << 20)) { result = $0 }
        #expect(await wait { failed && result != nil })
        #expect(result == false)
        w.close()
    }

    @Test("the fd's owner is kept until the writer is done with it")
    func ownerKept() async throws {
        final class Owner {}
        let (a, b) = Self.pair()
        defer { fdClose(a); fdClose(b) }
        weak var weakOwner: Owner?
        var closed = false
        do {
            let o = Owner()
            weakOwner = o
            let w = FDLineWriter(fd: a, owner: o, label: "test") {}
            w.close { closed = true }
        }
        #expect(await wait { closed })
        #expect(await wait { weakOwner == nil })
    }
}
