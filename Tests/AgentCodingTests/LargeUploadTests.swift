import Darwin
import Foundation
import Testing
@testable import bromure_ac

// A big file copied into a machine: one piece in memory at a time, goes on
// after a dropped link, never written twice, two copies at a time.
@Suite("Large uploads")
struct LargeUploadTests {
    /// The guest's file service in memory, with a link that can fail.
    final class Guest: @unchecked Sendable {
        var files: [String: Data] = [:]
        var places = true               // an agent that takes `offset`
        var free: Int64?
        /// Before the n-th write is done, or after it (its answer lost).
        var cutBefore: Set<Int> = [], cutAfter: Set<Int> = []
        var loseRenameAnswer = false
        var writes = 0, biggest = 0, ops: [String] = []
        func op(_ s: [String: Any]) async throws -> [String: Any] {
            let kind = s["op"] as! String, path = s["path"] as? String ?? ""
            ops.append(kind)
            switch kind {
            case "space":
                guard let free else { throw refused("unknown file op 'space'") }
                return ["free": free]
            case "write":
                writes += 1
                if cutBefore.contains(writes) { throw GuestExecError.connectionFailed }
                let d = Data(base64Encoded: s["data"] as! String)!
                biggest = max(biggest, d.count)
                if s["append"] as? Bool == true {
                    guard var f = files[path] else { throw refused("[Errno 2] No such file or directory") }
                    if places, let at = (s["offset"] as? NSNumber)?.intValue {
                        #expect(at <= f.count)
                        f.replaceSubrange(at..<min(f.count, at + d.count), with: d)
                        files[path] = f
                    } else { files[path] = f + d }
                } else { files[path] = d }
                if cutAfter.contains(writes) { throw GuestExecError.connectionFailed }
                return places ? ["size": files[path]!.count] : [:]
            case "rename":
                guard let f = files.removeValue(forKey: path) else { throw refused("[Errno 2] No such file or directory: 'x'") }
                files[s["dest"] as! String] = f
                if loseRenameAnswer { loseRenameAnswer = false; throw GuestExecError.connectionFailed }
            case "remove": files.removeValue(forKey: path)
            default: break
            }
            return [:]
        }
        func refused(_ t: String) -> Error { GuestExecError.commandFailed(exitCode: 1, stderr: t) }
    }
    private static let quick = FolderUpload.Patience(pauses: [0.001, 0.001, 0.001])

    private func source(_ bytes: Int) throws -> (URL, Data) {
        var d = Data(count: bytes)
        d.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, bytes) }
        let u = testTemp.appendingPathComponent("large-\(UUID().uuidString)")
        try d.write(to: u)
        return (u, d)
    }
    private func copy(_ u: URL, _ g: Guest) async throws {
        try await FolderUpload.$patience.withValue(Self.quick) {
            try await FolderUpload.write(u, to: "/d/f", label: "f", op: g.op, progress: nil)
        }
    }

    @Test("a cut before a piece or after it: the copy goes on, each byte once")
    func resumes() async throws {
        let (u, d) = try source(20 << 20)
        let g = Guest(); g.cutBefore = [1, 4]; g.cutAfter = [2, 6]; g.loseRenameAnswer = true
        try await copy(u, g)
        #expect(g.files == ["/d/f": d])
        #expect(g.biggest <= 6 << 20)
    }

    @Test("an older agent only appends: a lost answer fails the copy, never doubles a piece")
    func olderAgent() async throws {
        let (u, d) = try source(9 << 20)
        let g = Guest(); g.places = false
        try await copy(u, g)
        #expect(g.files == ["/d/f": d])
        let h = Guest(); h.places = false; h.cutAfter = [2]
        await #expect(throws: GuestExecError.self) { try await copy(u, h) }
        #expect(h.files.isEmpty)
    }

    @Test("a link that stays down gives up, and nothing half-copied stays")
    func givesUp() async throws {
        let (u, _) = try source(4 << 20)
        let g = Guest(); g.cutBefore = Set(2...50)
        await #expect(throws: GuestExecError.self) { try await copy(u, g) }
        #expect(g.files.isEmpty)
        #expect(g.writes == 5)
    }

    @Test("a machine without the room is told apart before the first byte")
    func room() async throws {
        let u = testTemp.appendingPathComponent("sparse-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: u.path, contents: nil)
        let h = try FileHandle(forWritingTo: u); try h.truncate(atOffset: 100 << 30); try h.close()
        let g = Guest(); g.free = 5 << 30
        await #expect(throws: FolderUpload.NoRoom.self) { try await copy(u, g) }
        #expect(g.writes == 0)
        try FileManager.default.removeItem(at: u)
    }

    @Test("stopped in the middle: the machine keeps nothing of it")
    func cancelled() async throws {
        let (u, _) = try source(20 << 20)
        let g = Guest()
        let t = Task { try await FolderUpload.write(u, to: "/d/f", label: "f", op: { s in
            try await Task.sleep(nanoseconds: 5_000_000)
            return try await g.op(s)
        }, progress: nil) }
        while g.writes < 2 { try await Task.sleep(nanoseconds: 1_000_000) }
        t.cancel()
        _ = await t.result
        #expect(g.files.isEmpty)
    }

    @Test("a source that can't be read is an error, not an empty file")
    func unreadable() async throws {
        let g = Guest()
        await #expect(throws: (any Error).self) { try await copy(URL(fileURLWithPath: "/nonexistent/x"), g) }
        #expect(g.files.isEmpty)
    }

    /// 1.5 GB through the real copy loop: this process must not grow with it.
    @Test("memory doesn't follow the file's size")
    func memory() async throws {
        let u = testTemp.appendingPathComponent("mem-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: u.path, contents: nil)
        let h = try FileHandle(forWritingTo: u); try h.truncate(atOffset: 1536 << 20); try h.close()
        defer { try? FileManager.default.removeItem(at: u) }
        let f = DroppedFile(name: "big.bin", data: Data(), isImage: false, file: u)
        #expect(f.byteCount == 1536 << 20)
        final class Peak: @unchecked Sendable { var held = 0, most = 0, sent = 0 }
        let p = Peak()
        try await FolderUpload.land(f, at: "/x/big.bin", op: { s in
            guard s["op"] as? String == "write" else { return [:] }
            let n = (s["data"] as! String).utf8.count
            p.most = max(p.most, n); p.sent += n / 4 * 3
            return ["size": 1]
        })
        #expect(p.sent >= 1536 << 20)
        #expect(p.most <= 8 << 20)
    }

    @Test("a dropped file past 8 MB stays on disk; one a request can't hold is refused unread")
    func dropped() async throws {
        let (u, d) = try source(9 << 20)
        let f = try #require(DroppedFile.from(u))
        #expect(f.file == u && f.data.isEmpty && f.byteCount == Int64(d.count))
        #expect(f.inlined()?.data == d)
        #expect(f.inlined(upTo: 1 << 20) == nil)
        await #expect(throws: DroppedFile.WireError.self) { try await DroppedFile.wireChecked([f], maxEncoded: 1 << 20) }
        #expect(f.named("a").file == u)
        let (s, sd) = try source(1000)
        #expect(DroppedFile.from(s)?.data == sd)
    }

    @Test("files a start's request can't hold go ahead of it, their paths in order")
    func ahead() async throws {
        let (u, d) = try source(9 << 20)
        let small = DroppedFile(name: "a.txt", data: Data("a".utf8), isImage: false)
        let big = try #require(DroppedFile.from(u))
        #expect(!FolderUpload.goAhead([small], message: "x"))
        #expect(FolderUpload.goAhead([small, big], message: "x"))
        #expect(FolderUpload.goAhead(Array(repeating: DroppedFile(name: "b", data: Data(count: 7 << 20), isImage: false), count: 2), message: nil))
        // A folder's size isn't known until it's packed: it goes ahead too.
        let dir = testTemp.appendingPathComponent("folder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: try source(9 << 20).0, to: dir.appendingPathComponent("noise"))
        let folder = DroppedFile(name: "f", data: Data(), isImage: false, folder: dir)
        #expect(FolderUpload.goAhead([folder], message: "x"))
        let gf = Guest()
        let at = try await FolderUpload.landAhead([small, folder], op: gf.op)
        #expect(at.count == 2 && gf.ops.contains("untar") && gf.biggest <= 6 << 20)
        #expect(gf.files.values.contains { $0.count > 8 << 20 })     // its archive, whole
        let g = Guest()
        let paths = try await FolderUpload.landAhead([small, big], op: g.op)
        #expect(paths.map { g.files[$0] } == [Data("a".utf8), d])
    }

    @Test("memory saver: a VM is kept for a piece that takes long, and for the next one")
    func keepsTheVM() {
        var m = MemorySaver.Copies(); let id = UUID()
        #expect(!m.isCopying(id))
        m.begin(id, "a")
        #expect(m.isCopying(id, now: Date() + 3600))
        m.end(id, "a", more: true)
        #expect(m.isCopying(id, now: Date() + 200))
        #expect(!m.isCopying(id, now: Date() + 400))
        m.begin(id, "b"); m.end(id, "b", more: false)   // b is in place, a isn't
        #expect(m.isCopying(id) && !m.isCopying(UUID()))
        m.begin(id, "a"); m.end(id, "a", more: false)
        #expect(!m.isCopying(id))
        m.begin(id, "a"); m.keep(only: [])
        #expect(!m.isCopying(id))
        // Which ops: an upload's own, a folder's by its archive; no reads.
        typealias C = MemorySaver.Copies
        #expect(C.target(["op": "write", "path": "p", "staged": true])?.more == true)
        #expect(C.target(["op": "write", "path": "p", "append": true, "offset": 5])?.more == true)
        #expect(C.target(["op": "write", "path": "p"])?.more == false)
        #expect(C.target(["op": "untar", "path": "/home", "archive": "/tmp/a"])?.path == "/tmp/a")
        #expect(C.target(["op": "rename", "path": "p", "dest": "d"])?.more == false)
        #expect(C.target(["op": "read", "path": "p"]) == nil)
    }

    nonisolated private static func offMain(_ seen: Peek) -> FolderUpload.FileOp {
        { _ in seen.main = seen.main || pthread_main_np() != 0; return ["size": 1] }
    }
    final class Peek: @unchecked Sendable { var main = false }
    @Test("started from the main thread, a copy reads and encodes off it")
    @MainActor func offMain() async throws {
        let (u, _) = try source(9 << 20)
        let seen = Peek()
        try await FolderUpload.write(u, to: "/d/f", label: "f", op: Self.offMain(seen), progress: nil)
        #expect(!seen.main)
    }

    @Test("a copy starts a workspace that's off, with its first answered request only")
    func wakes() async throws {
        let (u, _) = try source(3 << 20)
        final class Seen: @unchecked Sendable { var ops: [(String, Bool)] = [], fail = 1 }
        let seen = Seen(), g = Guest()
        try await FolderUpload.$patience.withValue(Self.quick) {
            try await FolderUpload.write(u, to: "/d/f", label: "f", op: FolderUpload.waking { op in
                seen.ops.append((op["op"] as! String, op["wake"] as? Bool == true))
                if seen.fail > 0 { seen.fail -= 1; throw GuestExecError.connectionFailed }
                return try await g.op(op)
            }, progress: nil)
        }
        #expect(seen.ops.map(\.1) == [true, true] + Array(repeating: false, count: seen.ops.count - 2))
        // Nothing is started only to clean up in.
        let h = Seen()
        await #expect(throws: GuestExecError.self) {
            try await FolderUpload.write(u, to: "/d/f", label: "f", op: FolderUpload.waking { op in
                h.ops.append((op["op"] as! String, op["wake"] as? Bool == true)); throw GuestExecError.vmOff
            }, progress: nil)
        }
        #expect(h.ops.map(\.0) == ["write", "remove"] && h.ops.map(\.1) == [true, false])
        #expect(FolderUpload.seconds(for: ["op": "mkdir", "wake": true]) > 300)
    }

    @Test("pieces follow the link")
    func pace() {
        var p = FolderUpload.Pace()
        for _ in 0..<5 { p.took(0.2) }
        #expect(p.bytes == 6 << 20)
        for _ in 0..<9 { p.took(20) }
        #expect(p.bytes == 256 << 10)
    }

    @Test("thirty files dropped together: two at a time, in order, each told when it ends")
    @MainActor func queue() async throws {
        let q = UploadQueue()
        var now = 0, most = 0, order: [Int] = [], ended: [Int] = []
        for i in 0..<30 {
            q.add(name: "\(i)", isDirectory: false, profileID: UUID(), path: "/\(i)") { _ in
                now += 1; most = max(most, now); order.append(i)
                try await Task.sleep(nanoseconds: 2_000_000)
                now -= 1
                if i == 7 { throw GuestExecError.busy }
            } done: { why in
                #expect((why != nil) == (i == 7))
                ended.append(i)
            }
        }
        while !q.items.isEmpty { try await Task.sleep(nanoseconds: 1_000_000) }
        #expect(most == 2)
        #expect(order == Array(0..<30))
        #expect(ended.count == 30)
    }

    @Test("one still waiting is stopped without having started")
    @MainActor func stopQueued() async throws {
        let q = UploadQueue()
        var ran: [String] = [], said: String?
        for n in ["a", "b"] {
            q.add(name: n, isDirectory: false, profileID: UUID(), path: n) { _ in
                ran.append(n); try await Task.sleep(nanoseconds: 20_000_000)
            } done: { _ in }
        }
        let c = q.add(name: "c", isDirectory: false, profileID: UUID(), path: "c") { _ in ran.append("c") } done: { said = $0 }
        q.cancel(c)
        #expect(said == "")
        while !q.items.isEmpty { try await Task.sleep(nanoseconds: 1_000_000) }
        #expect(ran == ["a", "b"])
    }

    @Test("the pane shows a file from the drop on, and hides the one it fills")
    @MainActor func listing() {
        let l = FileExplorerModel.shown(
            ["/h": [("a", false), (".bromure-\(UUID().uuidString).part", false), (".bromure-notes.part", false)]],
            uploads: [("/h/big.iso", false), ("/h/a", false), ("/h/closed/x", false)])
        #expect(l["/h"]?.map(\.name) == ["a", ".bromure-notes.part", "big.iso"])
    }

    @Test("time left")
    @MainActor func timeLeft() {
        let t0 = Date()
        #expect(UploadItem.secondsLeft(done: 50, total: 100, since: (t0, 0), now: t0 + 1) == nil)
        #expect(UploadItem.secondsLeft(done: 50, total: 100, since: (t0, 0), now: t0 + 10) == 10)
    }

    @Test("bromure-agentd: a piece sent again lands on itself, a late one makes no file, room is told",
          .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")))
    func guestAgent() throws {
        let d = testTemp.appendingPathComponent("pieces-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: d) }
        let agentd = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/AgentCoding/Resources/vm-setup/bromure-agentd.py")
        let py = Process()
        py.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        py.arguments = ["-I", "-c", """
            import importlib.util, sys, os, base64
            s = importlib.util.spec_from_file_location('agentd', sys.argv[1])
            m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
            f = os.path.join(sys.argv[2], 'f')
            def w(t, **k): return m._file_op(dict({'op': 'write', 'path': f, 'data': base64.b64encode(t).decode()}, **k))
            assert w(b'late', append=True, offset=0)['exit_code'] == 1 and not os.path.exists(f)
            assert w(b'abc', append=False, staged=True) == {'exit_code': 0, 'size': 3}
            for _ in range(2): assert w(b'def', append=True, offset=3) == {'exit_code': 0, 'size': 6}
            assert w(b'x', append=True, offset=9)['exit_code'] == 1
            assert open(f).read() == 'abcdef'
            assert w(b'gh', append=True) == {'exit_code': 0}
            assert open(f).read() == 'abcdefgh'
            assert m._file_op({'op': 'space', 'path': sys.argv[2]})['free'] > 0
            """, agentd.path, d.path]
        try py.run(); py.waitUntilExit()
        #expect(py.terminationStatus == 0)
    }
}
